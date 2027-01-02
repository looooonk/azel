//! Which surface owns keyboard input, and dispatch of keys to that surface.

use crate::app_shell::PendingElicitation;
use crate::app_shell::PendingUserInput;
use crate::app_shell::ShellState;
use crate::app_shell::account_auth::AccountAuthState;
use crate::app_shell::approval_action_from_key;
use crate::app_shell::backend::AppShellBackend;
use crate::app_shell::composer_navigation::ComposerNavigationLayout;
use crate::app_shell::elicitation_action_from_key;
use crate::app_shell::mcp_management::McpManagementState;
use crate::app_shell::navigation::DashboardRoute;
use crate::keymap::KeymapContext;
use crate::keymap::KeymapContextSet;
use crate::legacy_core::config::Config;
use color_eyre::Result;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyEventKind;
use crossterm::event::KeyModifiers;

#[derive(Clone, Copy)]
pub(in crate::app_shell) enum ActiveInputRoute {
    DiffView,
    ToolOutput,
    Preview,
    AgentLog,
    AgentPanel,
    Selector,
    CommandPalette,
    AccountAuth,
    SafetyBuffering,
    SessionDelete,
    Approval,
    ElicitationChoice,
    ElicitationEditing,
    ExternalAgentImport,
    McpManagement,
    PluginManagement,
    UserInput,
    RewindEditing,
    RewindForking,
}

impl ShellState {
    pub(in crate::app_shell) fn active_input_route(&self) -> Option<ActiveInputRoute> {
        if self.diff_view.is_some() {
            Some(ActiveInputRoute::DiffView)
        } else if self.preview.is_some() {
            Some(ActiveInputRoute::Preview)
        } else if self.tool_detail_open() {
            Some(ActiveInputRoute::ToolOutput)
        } else if self.agent_log.is_some() {
            Some(ActiveInputRoute::AgentLog)
        } else if self.agent_panel.is_some() {
            Some(ActiveInputRoute::AgentPanel)
        } else if self.selector.is_some() {
            Some(ActiveInputRoute::Selector)
        } else if self.command_palette.is_some() {
            Some(ActiveInputRoute::CommandPalette)
        } else if self.pending_account_auth.is_some() {
            Some(ActiveInputRoute::AccountAuth)
        } else if self.safety_buffering_modal_lines().is_some() {
            Some(ActiveInputRoute::SafetyBuffering)
        } else if self.pending_session_delete.is_some() {
            Some(ActiveInputRoute::SessionDelete)
        } else if self.pending_approval.is_some() {
            Some(ActiveInputRoute::Approval)
        } else if self.pending_elicitation.is_some() {
            if self
                .pending_elicitation
                .as_ref()
                .is_some_and(PendingElicitation::editing)
            {
                Some(ActiveInputRoute::ElicitationEditing)
            } else {
                Some(ActiveInputRoute::ElicitationChoice)
            }
        } else if self.pending_external_agent_import.is_some() {
            Some(ActiveInputRoute::ExternalAgentImport)
        } else if self.pending_mcp_management.is_some() {
            Some(ActiveInputRoute::McpManagement)
        } else if self.pending_plugin_management.is_some() {
            Some(ActiveInputRoute::PluginManagement)
        } else if self.pending_user_input.is_some() {
            Some(ActiveInputRoute::UserInput)
        } else if self.rewind.is_editing() {
            Some(ActiveInputRoute::RewindEditing)
        } else if self.rewind.is_forking() {
            Some(ActiveInputRoute::RewindForking)
        } else {
            None
        }
    }

    pub(in crate::app_shell) fn browsing_sessions_with_request(&self) -> bool {
        self.focused_dashboard_pane() == Some(DashboardRoute::Sessions)
            && self.has_pending_interactive_request()
    }

    /// Whether the surface owning the keyboard is reading literal text instead of commands.
    fn route_edits_text(&self, route: ActiveInputRoute) -> bool {
        match route {
            ActiveInputRoute::ElicitationEditing | ActiveInputRoute::RewindEditing => true,
            ActiveInputRoute::Selector => self.transcript_find.is_some(),
            ActiveInputRoute::AccountAuth => self
                .pending_account_auth
                .as_ref()
                .is_some_and(AccountAuthState::editing),
            ActiveInputRoute::McpManagement => self
                .pending_mcp_management
                .as_ref()
                .is_some_and(McpManagementState::editing),
            ActiveInputRoute::UserInput => self
                .pending_user_input
                .as_ref()
                .is_some_and(PendingUserInput::editing),
            ActiveInputRoute::DiffView
            | ActiveInputRoute::ToolOutput
            | ActiveInputRoute::Preview
            | ActiveInputRoute::AgentLog
            | ActiveInputRoute::AgentPanel
            | ActiveInputRoute::CommandPalette
            | ActiveInputRoute::SafetyBuffering
            | ActiveInputRoute::SessionDelete
            | ActiveInputRoute::Approval
            | ActiveInputRoute::ElicitationChoice
            | ActiveInputRoute::ExternalAgentImport
            | ActiveInputRoute::PluginManagement
            | ActiveInputRoute::RewindForking => false,
        }
    }

    pub(super) fn keybinding_contexts(&self) -> KeymapContextSet {
        use KeymapContext::*;
        if self.browsing_sessions_with_request() {
            return KeymapContextSet::new(List);
        }
        match self.active_input_route() {
            Some(
                ActiveInputRoute::DiffView
                | ActiveInputRoute::Preview
                | ActiveInputRoute::ToolOutput
                | ActiveInputRoute::AgentLog
                | ActiveInputRoute::AgentPanel,
            ) => KeymapContextSet::new(Pager).with_copy(),
            Some(ActiveInputRoute::Approval) => KeymapContextSet::new(Approval).with(List),
            Some(route) if self.route_edits_text(route) => match route {
                ActiveInputRoute::UserInput => KeymapContextSet::answer_editor(),
                _ => KeymapContextSet::new(Editor).with(List),
            },
            Some(_) => KeymapContextSet::new(List),
            None if self.dashboard_focused() => {
                if self.dashboard_pane_edits_text() {
                    KeymapContextSet::new(Editor).with(List)
                } else {
                    KeymapContextSet::new(List)
                }
            }
            None if self.transcript_selection.is_some() => KeymapContextSet::new(Pager).with_copy(),
            None => KeymapContextSet::new(Global)
                .with(Chat)
                .with(Composer)
                .with(Editor)
                .with(Voice),
        }
    }

    pub(in crate::app_shell) fn composer_owns_focus(&self) -> bool {
        self.active_input_route().is_none()
            && !self.dashboard_focused()
            && self.transcript_selection.is_none()
    }

    /// Whether a held key may act again. Only editing keys, navigation keys, and literal text
    /// repeat, so holding a shortcut cannot submit, toggle, or delete more than once.
    pub(super) fn accepts_repeat(&self, key: KeyEvent) -> bool {
        if let KeyCode::Char(ch) = key.code
            && !ch.is_control()
        {
            return matches!(key.modifiers, KeyModifiers::NONE | KeyModifiers::SHIFT)
                && self.plain_text_repeat_enabled();
        }
        matches!(
            key.code,
            KeyCode::Backspace
                | KeyCode::Char('\u{007f}')
                | KeyCode::Delete
                | KeyCode::Left
                | KeyCode::Right
                | KeyCode::Up
                | KeyCode::Down
                | KeyCode::Home
                | KeyCode::End
                | KeyCode::PageUp
                | KeyCode::PageDown
        )
    }

    fn plain_text_repeat_enabled(&self) -> bool {
        match self.active_input_route() {
            // Typing over a question's choices starts its text answer, so repeats count even
            // before the answer editor is open.
            Some(ActiveInputRoute::UserInput) => true,
            Some(route) => self.route_edits_text(route),
            None if self.dashboard_focused() => self.dashboard_pane_edits_text(),
            None => self.transcript_selection.is_none(),
        }
    }

    pub(super) async fn handle_active_input_route<S>(
        &mut self,
        key: KeyEvent,
        config: &Config,
        app_server: &mut S,
        layout: ComposerNavigationLayout,
    ) -> Result<Option<bool>>
    where
        S: AppShellBackend,
    {
        let Some(route) = self.active_input_route() else {
            return Ok(None);
        };
        match route {
            ActiveInputRoute::DiffView => {
                self.handle_diff_view_key(key);
            }
            ActiveInputRoute::Preview => {
                if key.kind != KeyEventKind::Release {
                    if matches!(key.code, KeyCode::Esc | KeyCode::Char('q')) {
                        self.preview = None;
                    } else if key.code == KeyCode::Char('y')
                        && key.modifiers.is_empty()
                        && let Some(crate::app_shell::preview::Preview::Command(report)) =
                            &mut self.preview
                    {
                        report.copy(&mut self.clipboard_lease);
                    } else if let Some(preview) = &mut self.preview {
                        preview.scroll(key.code);
                    }
                }
            }
            ActiveInputRoute::ToolOutput => {
                self.handle_tool_output_key(key);
            }
            ActiveInputRoute::AgentPanel => self.agent_panel_key(key, config, app_server),
            ActiveInputRoute::AgentLog => {
                if key.kind == KeyEventKind::Press
                    && key.modifiers == KeyModifiers::NONE
                    && matches!(key.code, KeyCode::Char('r'))
                {
                    self.reload_agent_log(config, app_server);
                } else {
                    self.handle_agent_log_key(key);
                }
            }
            ActiveInputRoute::Selector => {
                self.handle_selector_key(key, app_server).await?;
                self.apply_pending_harness(config, app_server).await?;
            }
            ActiveInputRoute::CommandPalette => {
                self.handle_command_palette_key(key, config, app_server)
                    .await?;
            }
            ActiveInputRoute::AccountAuth => {
                return self
                    .handle_account_auth_key(key, app_server)
                    .await
                    .map(Some);
            }
            ActiveInputRoute::SafetyBuffering => {
                self.handle_safety_buffering_key(key, config, app_server)
                    .await;
            }
            ActiveInputRoute::SessionDelete => {
                self.handle_session_delete_key(key, app_server).await?;
            }
            ActiveInputRoute::Approval => {
                if let Some(action) = self
                    .pending_approval
                    .as_ref()
                    .and_then(|pending| approval_action_from_key(pending, key))
                {
                    self.handle_pending_approval_action(app_server, action)
                        .await?;
                }
            }
            ActiveInputRoute::ElicitationChoice => {
                if let Some(action) = elicitation_action_from_key(key) {
                    self.handle_pending_elicitation_action(app_server, action)
                        .await?;
                }
            }
            ActiveInputRoute::UserInput => {
                self.handle_question_key(key, layout, app_server).await?;
            }
            ActiveInputRoute::ElicitationEditing => {
                return self.handle_user_input_key(key, app_server).await.map(Some);
            }
            ActiveInputRoute::ExternalAgentImport => {
                self.handle_external_agent_import_key(key, app_server)
                    .await?;
            }
            ActiveInputRoute::McpManagement => {
                self.handle_mcp_management_key(key, app_server).await?;
            }
            ActiveInputRoute::PluginManagement => {
                self.handle_plugin_management_key(key, app_server).await?;
            }
            ActiveInputRoute::RewindEditing | ActiveInputRoute::RewindForking => {
                return Ok(Some(self.handle_rewind_key(key, config, app_server)));
            }
        }
        Ok(Some(false))
    }
}

#[cfg(test)]
#[path = "active_route_tests.rs"]
mod tests;
