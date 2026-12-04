//! The harness picker beside the model picker in the Message pane, the
//! Claude Code permission menu that replaces Codex's for Claude Code sessions,
//! and the Claude Code state the shell mirrors from the bridge.
//!
//! A session can switch harnesses until its first message. Switching starts
//! a fresh session on the other harness in the same project; after the first
//! message the harness stays fixed until `/new` or `/clear`.

use super::ShellState;
use super::TranscriptKind;
use super::backend::AppShellBackend;
use super::backend_actions::ActionGroup;
use super::composer::ComposerState;
use super::composer_toolbar::ComposerControl;
use super::selector::SelectorOption;
use super::selector::SelectorState;
use super::selector::SelectorValue;
use super::slash_command_popup::HarnessCommand;
use crate::harness::ClaudePermissionMode;
use crate::harness::Harness;
use crate::legacy_core::config::Config;
use azel_claude_bridge::CLAUDE_PROVIDER_ID;
use codex_protocol::ThreadId;
use color_eyre::Result;

/// A harness change the user asked for, from the menu to the new session.
#[derive(Debug, Default)]
pub(super) struct HarnessSwitch {
    /// Picked from the menu; applied where the config is at hand.
    pub(super) picked: Option<Harness>,
    /// Last task snapshot displayed for a particular session.
    tasks_revision: Option<(ThreadId, u64)>,
    /// An empty command catalog is a valid answer from Claude Code.
    commands_loaded: bool,
    /// The empty session being replaced, and the draft typed into it.
    pub(super) replacing: Option<(ThreadId, ComposerState)>,
}

impl ShellState {
    pub(super) fn harness(&self) -> Harness {
        Harness::of_provider(&self.model_provider_id)
    }

    /// Whether the session has started, which fixes its harness.
    pub(super) fn harness_locked(&self) -> bool {
        self.active_turn_id.is_some()
            || self
                .transcript
                .iter()
                .any(|line| line.kind == TranscriptKind::User)
    }

    pub(super) fn open_harness_picker(&mut self) {
        if self.harness_locked() {
            self.show_hint(format!(
                "This session runs on {} · /new to start one on another harness",
                self.harness().label()
            ));
            return;
        }
        let options = Harness::ALL
            .into_iter()
            .map(|harness| {
                SelectorOption::new(
                    SelectorValue::Harness(harness),
                    format!("{} {}", harness.icon(), harness.label()),
                    harness.description(),
                )
                .current(harness == self.harness())
            })
            .collect();
        self.open_selector(
            SelectorState::new("Harness", options).anchored_menu(ComposerControl::Harness),
        );
    }

    /// Starts a fresh session on the harness picked from the menu.
    pub(super) async fn apply_pending_harness<S: AppShellBackend>(
        &mut self,
        config: &Config,
        app_server: &mut S,
    ) -> Result<()> {
        let Some(harness) = self.harness_switch.picked.take() else {
            return Ok(());
        };
        if harness == self.harness() {
            return Ok(());
        }
        if self.harness_locked() {
            self.open_harness_picker();
            return Ok(());
        }
        let (provider, model) = match harness {
            Harness::Codex => (config.model_provider_id.clone(), config.model.clone()),
            Harness::ClaudeCode => (CLAUDE_PROVIDER_ID.to_string(), None),
        };
        let mut project = None;
        if let Some(lib) = &self.projects.library
            && let Ok(source) = lib.source(self.harness())
            && let Some(id) = lib
                .db
                .membership(source, &self.thread_id.to_string())
                .await
                .map_err(|e| color_eyre::eyre::eyre!("{e:#}"))?
        {
            project = lib
                .db
                .projects()
                .await
                .map_err(|e| color_eyre::eyre::eyre!("{e:#}"))?
                .into_iter()
                .find(|p| p.id == id);
            // Switching a draft preserves its workspace unless the target runs on another host.
            if lib.host(harness).ok() == lib.host(self.harness()).ok()
                && let Some(p) = &mut project
            {
                p.roots.clear();
            }
        }
        if self.block_concurrent_switch() {
            return Ok(());
        }
        self.next_model_provider = Some(provider);
        self.next_provider_model = model;
        self.harness_switch.replacing = Some((self.thread_id, self.composer.clone_without_queue()));
        let started = self
            .new_session_in(config, app_server, project.as_ref())
            .await;
        if started.is_err() {
            self.cancel_harness_replacement();
        }
        started
    }

    pub(super) fn cancel_harness_replacement(&mut self) {
        if self.harness_switch.replacing.take().is_some() {
            self.next_model_provider = None;
            self.next_provider_model = None;
        }
    }

    /// Takes the session a harness switch is replacing, before the new
    /// session takes focus.
    pub(super) fn take_harness_replacement(&mut self) -> Option<(ThreadId, ComposerState)> {
        let (id, original) = self.harness_switch.replacing.take()?;
        let draft = if id == self.thread_id {
            self.composer.clone_without_queue()
        } else {
            original
        };
        Some((id, draft))
    }

    /// Drops the empty session a harness switch replaced and carries its draft over.
    pub(super) async fn finish_harness_switch<S: AppShellBackend>(
        &mut self,
        replaced: (ThreadId, ComposerState),
        app_server: &S,
    ) {
        let (thread_id, draft) = replaced;
        if thread_id != self.thread_id {
            self.release_background_session(thread_id, app_server).await;
        }
        if !draft.is_empty() && self.composer.is_empty() {
            self.composer = draft;
        }
    }

    /// Picks up Claude Code's commands, and this session's background tasks
    /// and permission mode, which Claude Code also changes on its own, such
    /// as when it enters plan mode. These are in-memory reads, so this runs on
    /// every loop of the shell.
    pub(super) fn poll_claude_state<S: AppShellBackend>(&mut self, app_server: &S) -> bool {
        if self.claude.is_none() {
            return false;
        }
        let Some(host) = app_server.claude_host() else {
            return false;
        };
        let thread_id = self.thread_id.to_string();
        let mut changed = false;
        // A permission save in flight shows its own result when it finishes.
        if !self.has_pending_backend_action(ActionGroup::Settings)
            && let Some(mode) = host
                .thread_settings(&thread_id)
                .and_then(|settings| settings.permission_mode)
            && let Some(claude) = self.claude.as_mut()
        {
            let mode = ClaudePermissionMode::from_claude(&mode);
            changed = claude.permission_mode != mode;
            claude.permission_mode = mode;
        }
        if !self.harness_switch.commands_loaded
            && let Some(catalog) = host.cached_catalog()
        {
            self.harness_switch.commands_loaded = true;
            self.harness_commands = catalog
                .commands
                .into_iter()
                .map(|command| HarnessCommand {
                    name: format!("/{}", command.name),
                    description: command.description,
                })
                .collect();
            changed |= !self.harness_commands.is_empty();
        }
        let revision = (self.thread_id, host.background_tasks_revision(&thread_id));
        if self.harness_switch.tasks_revision != Some(revision) {
            self.harness_switch.tasks_revision = Some(revision);
            let tasks = host.background_tasks(&thread_id);
            changed |= tasks != self.claude_tasks;
            self.claude_tasks = tasks;
        }
        changed
    }

    /// What the composer border shows while Claude Code works in the
    /// background, such as a monitor waiting for a CI run to finish.
    pub(super) fn background_task_hint(&self) -> Option<String> {
        let mut running = self.claude_tasks.iter().filter(|task| {
            task.status == azel_claude_bridge::TaskStatus::Running && task.backgrounded
        });
        let first = running.next()?;
        let others = running.count();
        let description: String = first.description.chars().take(48).collect();
        Some(match others {
            0 => format!("⧗ {description} · /ps"),
            others => format!("⧗ {description} +{others} more · /ps"),
        })
    }

    /// The Claude Code permission menu, in place of Codex's.
    pub(super) fn claude_permission_selector(
        &self,
        current: ClaudePermissionMode,
    ) -> SelectorState<SelectorValue> {
        let options = ClaudePermissionMode::ALL
            .into_iter()
            .map(|mode| {
                SelectorOption::new(
                    SelectorValue::ClaudePermission(mode),
                    mode.caption(),
                    mode.description(),
                )
                .current(mode == current)
                .danger(mode.is_dangerous())
            })
            .collect();
        SelectorState::new("Permissions", options).anchored_menu(ComposerControl::Permissions)
    }
}
