//! The harness picker beside the model picker in the Message pane, and the
//! Claude Code permission menu that replaces Codex's for Claude Code sessions.
//!
//! A session can switch harnesses until its first message. Switching starts
//! a fresh session on the other harness in the same project; after the first
//! message the harness stays fixed until `/new` or `/clear`.

use super::ShellState;
use super::TranscriptKind;
use super::backend::AppShellBackend;
use super::backend_actions::ActionGroup;
use super::backend_actions::BackendActionResult;
use super::composer_toolbar::ComposerControl;
use super::selector::SelectorOption;
use super::selector::SelectorState;
use super::selector::SelectorValue;
use super::slash_command_popup::HarnessCommand;
use crate::harness::ClaudePermissionMode;
use crate::harness::Harness;
use crate::legacy_core::config::Config;
use azel_claude_bridge::CLAUDE_PROVIDER_ID;
use codex_app_server_protocol::ThreadSettingsUpdateParams;
use codex_protocol::ThreadId;
use color_eyre::Result;

/// A harness change the user asked for, from the menu to the new session.
#[derive(Debug, Default)]
pub(super) struct HarnessSwitch {
    /// Picked from the menu; applied where the config is at hand.
    pub(super) picked: Option<Harness>,
    /// The empty session being replaced, and the draft typed into it.
    replacing: Option<(ThreadId, String)>,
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
        self.next_model_provider = Some(provider);
        self.next_provider_model = model;
        let project = self
            .session_list
            .project_for_thread(self.thread_id)
            .and_then(|id| self.projects.group(id))
            .map(|group| group.project.clone());
        self.harness_switch.replacing = Some((self.thread_id, self.composer.submission_text()));
        self.new_session_in(config, app_server, project.as_ref())
            .await
    }

    /// Takes the session a harness switch is replacing, before the new
    /// session takes focus.
    pub(super) fn take_harness_replacement(&mut self) -> Option<(ThreadId, String)> {
        self.harness_switch.replacing.take()
    }

    /// Drops the empty session a harness switch replaced and carries its draft over.
    pub(super) async fn finish_harness_switch<S: AppShellBackend>(
        &mut self,
        replaced: (ThreadId, String),
        app_server: &S,
    ) {
        let (thread_id, draft) = replaced;
        if thread_id != self.thread_id {
            self.release_background_session(thread_id, app_server).await;
        }
        if !draft.is_empty() && self.composer.is_empty() {
            self.composer.set_text(draft);
        }
    }

    /// Picks up Claude Code's commands and this session's background tasks.
    /// Both are in-memory reads, so this runs on every loop of the shell.
    pub(super) fn poll_claude_state<S: AppShellBackend>(&mut self, app_server: &S) -> bool {
        if self.claude.is_none() {
            return false;
        }
        let Some(host) = app_server.claude_host() else {
            return false;
        };
        let mut changed = false;
        if self.harness_commands.is_empty()
            && let Some(catalog) = host.cached_catalog()
        {
            self.harness_commands = catalog
                .commands
                .iter()
                .map(|command| HarnessCommand {
                    name: format!("/{}", command.name),
                    description: command.description.clone(),
                })
                .collect();
            changed = true;
        }
        let tasks = host.background_tasks(&self.thread_id.to_string());
        if tasks != self.claude_tasks {
            self.claude_tasks = tasks;
            changed = true;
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

    pub(super) fn apply_claude_permission<S: AppShellBackend>(
        &mut self,
        mode: ClaudePermissionMode,
        app_server: &S,
    ) {
        self.selector = None;
        let Some(settings) = self.claude.as_mut() else {
            return;
        };
        settings.permission_mode = mode;
        let update = ThreadSettingsUpdateParams {
            thread_id: self.thread_id.to_string(),
            permissions: Some(mode.id().to_string()),
            ..Default::default()
        };
        let persist = app_server.persist_settings_update_in_background(Vec::new(), Some(update));
        self.start_backend_action(ActionGroup::Settings, "saving permissions", async move {
            BackendActionResult::ClaudeSettingsSaved(
                persist.await.map_err(|error| error.to_string()),
            )
        });
    }
}
