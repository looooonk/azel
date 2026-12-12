use super::DashboardRouteStep;
use super::LocalSlashCommand;
use super::LocalSlashCommandOutcome;
use super::ShellState;
use super::TRANSCRIPT_PAGE_SCROLL_STEP;
use super::TRANSCRIPT_SELECTION_STEP;
use super::backend::AppShellBackend;
use super::composer_navigation::ComposerNavigationLayout;
use super::dashboard_route_from_key;
use super::dashboard_route_step_from_key;
use super::navigation::DashboardRoute;
use super::shell_command::ShellCommand;
use super::transcript_copy::response_ordinal_from_alt_key;
use crate::key_hint;
use crate::legacy_core::config::Config;
use crate::text_input::text_input_action_from_key;
use color_eyre::Result;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyEventKind;
use crossterm::event::KeyModifiers;
use ratatui::layout::Rect;

use super::keybindings::ResolvedKey;
use crate::keymap::KeymapContext;

mod active_route;
pub(super) use active_route::ActiveInputRoute;

const DASHBOARD_PAGE_SCROLL_STEP: usize = 8;

impl ShellState {
    #[cfg(test)]
    pub(super) async fn handle_key<S>(
        &mut self,
        key: KeyEvent,
        config: &Config,
        app_server: &mut S,
    ) -> Result<bool>
    where
        S: AppShellBackend,
    {
        self.handle_key_with_composer_layout(
            key,
            ComposerNavigationLayout::LogicalLines,
            config,
            app_server,
        )
        .await
    }

    pub(super) async fn handle_key_in_area<S>(
        &mut self,
        area: Rect,
        key: KeyEvent,
        config: &Config,
        app_server: &mut S,
    ) -> Result<bool>
    where
        S: AppShellBackend,
    {
        self.handle_key_with_composer_layout(
            key,
            ComposerNavigationLayout::Area(area),
            config,
            app_server,
        )
        .await
    }

    #[cfg(test)]
    pub(super) async fn handle_key_with_transcript_copy<S>(
        &mut self,
        key: KeyEvent,
        config: &Config,
        app_server: &mut S,
        copy_fn: impl FnOnce(&str) -> Result<Option<crate::clipboard_copy::ClipboardLease>, String>,
    ) -> Result<bool>
    where
        S: AppShellBackend,
    {
        self.handle_key_with_composer_layout_and_transcript_copy(
            key,
            ComposerNavigationLayout::LogicalLines,
            config,
            app_server,
            copy_fn,
        )
        .await
    }

    async fn handle_key_with_composer_layout<S>(
        &mut self,
        key: KeyEvent,
        composer_navigation_layout: ComposerNavigationLayout,
        config: &Config,
        app_server: &mut S,
    ) -> Result<bool>
    where
        S: AppShellBackend,
    {
        self.handle_key_with_composer_layout_and_transcript_copy(
            key,
            composer_navigation_layout,
            config,
            app_server,
            crate::clipboard_copy::copy_to_clipboard,
        )
        .await
    }

    async fn handle_key_with_composer_layout_and_transcript_copy<S>(
        &mut self,
        key: KeyEvent,
        composer_navigation_layout: ComposerNavigationLayout,
        config: &Config,
        app_server: &mut S,
        copy_fn: impl FnOnce(&str) -> Result<Option<crate::clipboard_copy::ClipboardLease>, String>,
    ) -> Result<bool>
    where
        S: AppShellBackend,
    {
        if !matches!(key.kind, KeyEventKind::Press | KeyEventKind::Repeat) {
            return Ok(false);
        }
        if self.projects.settings.is_some() {
            self.handle_project_settings_key(key, config, app_server)
                .await;
            return Ok(false);
        }
        if self.dashboard_visible
            && self.session_list.focused
            && self.dashboard_route == DashboardRoute::Sessions
            && self.projects.editor.is_some()
        {
            self.handle_project_editor(key, config, app_server).await;
            return Ok(false);
        }
        self.input_hint = None;
        let contexts = self.keybinding_contexts();
        let fixed_exit = key_hint::ctrl(KeyCode::Char('c')).is_press(key)
            && (self.side_parent.is_some()
                || self.active_turn_id.is_none() && !self.has_pending_shell_command());
        let resolved = if fixed_exit {
            ResolvedKey::Key(key)
        } else {
            self.keybindings.resolve(key, contexts)
        };
        let key = match resolved {
            ResolvedKey::Navigation(key) if self.transcript_find.is_some() => {
                if key.kind == KeyEventKind::Press
                    || !matches!(key.code, KeyCode::Enter | KeyCode::Esc)
                {
                    self.handle_selector_navigation(key, app_server).await?;
                }
                return Ok(false);
            }
            ResolvedKey::Key(key) | ResolvedKey::Navigation(key) => key,
            ResolvedKey::Consumed => return Ok(false),
            ResolvedKey::Shortcut(action) => {
                if key.kind == KeyEventKind::Press {
                    self.dispatch_keybinding(action, config, app_server).await?;
                }
                return Ok(false);
            }
        };
        if self.has_pending_interactive_request() {
            if dashboard_route_from_key(key) == Some(DashboardRoute::Sessions) {
                self.dashboard_visible = true;
                self.set_dashboard_route(DashboardRoute::Sessions);
                self.session_list.focused = true;
                self.start_session_list_refresh(app_server);
                return Ok(false);
            }
            if key_hint::ctrl(KeyCode::Char('n')).is_press(key) {
                self.start_new_session(config, app_server).await?;
                return Ok(false);
            }
            if self.browsing_sessions_with_request() {
                self.handle_session_list_key(key, config, app_server)
                    .await?;
                return Ok(false);
            }
        }
        if let Some(pending) = self.pending_user_input.as_mut() {
            pending.snooze_auto_resolution();
        }
        let is_plain_text_repeat = if key.kind == KeyEventKind::Repeat
            && let KeyCode::Char(ch) = key.code
            && !ch.is_control()
            && matches!(key.modifiers, KeyModifiers::NONE | KeyModifiers::SHIFT)
        {
            self.plain_text_repeat_enabled()
        } else {
            false
        };
        if key.kind == KeyEventKind::Repeat
            && !is_plain_text_repeat
            && !matches!(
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
        {
            return Ok(false);
        }
        if matches!(key.code, KeyCode::Modifier(_)) {
            return Ok(false);
        }
        if self.handle_text_copy_shortcut_with(key, crate::clipboard_copy::copy_to_clipboard) {
            self.exit_confirmation_pending = false;
            return Ok(false);
        }
        let is_ctrl_c =
            key.modifiers.contains(KeyModifiers::CONTROL) && matches!(key.code, KeyCode::Char('c'));
        if is_ctrl_c && self.side_parent.is_some() {
            self.return_from_side(app_server).await?;
            return Ok(false);
        }
        if is_ctrl_c {
            if self.active_turn_id.is_some() {
                self.exit_confirmation_pending = false;
                self.interrupt_active_turn(app_server).await?;
                return Ok(false);
            }
            if self.has_pending_shell_command() {
                self.cancel_shell_command();
                self.exit_confirmation_pending = false;
                return Ok(false);
            }
            return Ok(self.confirm_exit());
        }
        if matches!(key.code, KeyCode::Esc) && self.has_text_selection() {
            self.exit_confirmation_pending = false;
            self.clear_text_selections();
            return Ok(false);
        }
        self.clear_transcript_text_selection();
        if !matches!(key.code, KeyCode::Esc) {
            self.exit_confirmation_pending = false;
        }
        if contexts.contains(KeymapContext::Pager)
            && self.keybindings.configured("global", "copy")
            && key_hint::ctrl(KeyCode::Char('o')).is_press(key)
        {
            self.copy_selected_transcript_with(copy_fn);
            return Ok(false);
        }
        if key.modifiers.contains(KeyModifiers::SHIFT)
            && (contexts.contains(KeymapContext::Composer)
                || matches!(
                    self.active_input_route(),
                    Some(ActiveInputRoute::RewindEditing)
                ))
            && self.extend_composer_selection(key, composer_navigation_layout)
        {
            self.slash_command_popup.reset();
            return Ok(false);
        }
        if let Some(exit) = self
            .handle_active_input_route(key, config, app_server, composer_navigation_layout)
            .await?
        {
            return Ok(exit);
        }
        if key.modifiers.contains(KeyModifiers::CONTROL) && matches!(key.code, KeyCode::Char('v')) {
            self.paste_image().await;
            return Ok(false);
        }
        if key.modifiers.contains(KeyModifiers::CONTROL) && matches!(key.code, KeyCode::Char('d')) {
            self.toggle_dashboard();
            if self.dashboard_visible && self.dashboard_route == DashboardRoute::Sessions {
                self.start_session_list_refresh(app_server);
            }
            return Ok(false);
        }
        if key.modifiers.contains(KeyModifiers::CONTROL) && matches!(key.code, KeyCode::Char('o')) {
            self.copy_selected_transcript_with(copy_fn);
            return Ok(false);
        }
        if let Some(ordinal) = response_ordinal_from_alt_key(key) {
            self.copy_response_with(ordinal, copy_fn);
            return Ok(false);
        }
        if key.modifiers.contains(KeyModifiers::CONTROL) && matches!(key.code, KeyCode::Char('n')) {
            self.start_new_session(config, app_server).await?;
            return Ok(false);
        }
        if let Some(route) = dashboard_route_from_key(key) {
            let route_already_visible = self.dashboard_visible && self.dashboard_route == route;
            self.dashboard_visible = true;
            self.set_dashboard_route(route);
            self.session_list.focused = route_already_visible && route == DashboardRoute::Sessions;
            if self.session_list.focused && !self.projects.groups.is_empty() {
                self.project_menu(super::project_hub::HubView::Browse);
            }
            self.settings.focused = route_already_visible && route == DashboardRoute::Settings;
            self.agents_focused = route_already_visible && route == DashboardRoute::Agents;
            if self.settings.focused {
                self.settings.reveal_selection.set(true);
            }
            if self.dashboard_focused() {
                self.dashboard_scroll.set(0);
            }
            if route == DashboardRoute::Sessions {
                self.start_session_list_refresh(app_server);
            }
            return Ok(false);
        }
        let dashboard_text_input_focused = self.dashboard_visible
            && match self.dashboard_route {
                DashboardRoute::Sessions => {
                    self.session_list.focused
                        && (self.session_list.search_active() || self.session_list.renaming())
                }
                DashboardRoute::Settings => self.settings.focused && self.settings.editing(),
                DashboardRoute::Agents | DashboardRoute::Status => false,
            };
        if self.composer.is_empty()
            && (self.dashboard_focused() && !dashboard_text_input_focused
                || text_input_action_from_key(key).is_none())
            && let Some(step) =
                dashboard_route_step_from_key(key, /*allow_word_motion_fallback*/ true)
        {
            let route = match step {
                DashboardRouteStep::Previous => self.dashboard_route.previous(),
                DashboardRouteStep::Next => self.dashboard_route.next(),
            };
            self.set_dashboard_route(route);
            if route == DashboardRoute::Sessions {
                self.start_session_list_refresh(app_server);
            }
            self.session_list.focused = false;
            self.settings.focused = false;
            self.agents_focused = false;
            return Ok(false);
        }
        let edit_previous_queued = key_hint::alt(KeyCode::Up).is_press(key);
        let edit_next_queued = key_hint::alt(KeyCode::Down).is_press(key);
        let reorder_previous_queued =
            key.modifiers == (KeyModifiers::ALT | KeyModifiers::SHIFT) && key.code == KeyCode::Up;
        let reorder_next_queued =
            key.modifiers == (KeyModifiers::ALT | KeyModifiers::SHIFT) && key.code == KeyCode::Down;
        if self.composer.queued_edit_position().is_some()
            && (reorder_previous_queued || reorder_next_queued)
        {
            self.composer
                .reorder_queued_message(if reorder_previous_queued { -1 } else { 1 });
            self.sync_composer_queue_edits(app_server);
            return Ok(false);
        }
        if self.composer.has_queued_messages() && (edit_previous_queued || edit_next_queued) {
            self.session_list.focused = false;
            self.settings.focused = false;
            self.agents_focused = false;
            self.clear_transcript_selection();
            let editing = if edit_previous_queued {
                self.composer.edit_previous_queued_message();
                self.composer.queued_edit_position().is_some()
            } else {
                self.composer.edit_next_queued_message()
            };
            if !editing {
                self.show_hint("structured queued messages cannot be edited");
            }
            self.sync_composer_queue_edits(app_server);
            return Ok(false);
        }
        if self.transcript_selection.is_some()
            && let Some(handled) = self.handle_transcript_selection_key(key)
        {
            return Ok(handled);
        }
        if key.modifiers.contains(KeyModifiers::ALT)
            && matches!(key.code, KeyCode::Up | KeyCode::Down)
        {
            if key.code == KeyCode::Up {
                self.move_transcript_selection_up(TRANSCRIPT_SELECTION_STEP);
            } else {
                self.move_transcript_selection_down(TRANSCRIPT_SELECTION_STEP);
            }
            return Ok(false);
        }
        if self.dashboard_visible
            && self.dashboard_route == DashboardRoute::Sessions
            && self.session_list.focused
            && self
                .handle_session_list_key(key, config, app_server)
                .await?
        {
            return Ok(false);
        }
        if self.dashboard_visible
            && self.dashboard_route == DashboardRoute::Settings
            && self.settings.focused
            && self.handle_settings_key(key, app_server).await?
        {
            return Ok(false);
        }
        if self.dashboard_visible
            && self.dashboard_route == DashboardRoute::Agents
            && self.agents_focused
            && matches!(key.code, KeyCode::Enter | KeyCode::Char('m'))
            && matches!(key.modifiers, KeyModifiers::NONE)
        {
            if key.code == KeyCode::Enter {
                self.open_selected_agent_log(config, app_server);
            } else {
                self.open_agent_panel(app_server);
            }
            return Ok(false);
        }
        if self.handle_agent_activity_key(key) {
            return Ok(false);
        }
        if self.dashboard_visible
            && self.dashboard_route == DashboardRoute::Settings
            && key.modifiers == KeyModifiers::NONE
            && matches!(key.code, KeyCode::PageUp | KeyCode::PageDown)
        {
            let scroll = self.dashboard_scroll.get();
            self.dashboard_scroll.set(if key.code == KeyCode::PageUp {
                scroll.saturating_sub(DASHBOARD_PAGE_SCROLL_STEP)
            } else {
                scroll.saturating_add(DASHBOARD_PAGE_SCROLL_STEP)
            });
            return Ok(false);
        }
        if self.dashboard_focused()
            && matches!(key.modifiers, KeyModifiers::NONE | KeyModifiers::SHIFT)
        {
            return Ok(false);
        }
        match self.handle_slash_command_popup_key(key) {
            super::SlashCommandPopupKeyResult::Consumed => return Ok(false),
            super::SlashCommandPopupKeyResult::Submit
            | super::SlashCommandPopupKeyResult::Unhandled => {}
        }
        if !self.dashboard_focused()
            && let Some(result) = self.composer.edit_key(key)
        {
            self.slash_command_popup.reset();
            self.report_composer_insert(result);
            return Ok(false);
        }
        if key.modifiers.contains(KeyModifiers::CONTROL) && matches!(key.code, KeyCode::Char('p')) {
            self.open_command_palette();
            return Ok(false);
        }
        if key.modifiers.contains(KeyModifiers::ALT) && matches!(key.code, KeyCode::Char('m')) {
            self.open_composer_picker(super::composer_toolbar::ComposerControl::Model);
            return Ok(false);
        }
        if key.modifiers.contains(KeyModifiers::ALT) && matches!(key.code, KeyCode::Char('e')) {
            self.open_reasoning_selector();
            return Ok(false);
        }
        if key.modifiers.contains(KeyModifiers::ALT) && matches!(key.code, KeyCode::Char('h')) {
            self.open_harness_picker();
            return Ok(false);
        }
        match key.code {
            KeyCode::Esc => Ok(self.confirm_exit()),
            KeyCode::Enter => {
                if self.reject_oversized_composer() {
                    return Ok(false);
                }
                let finished_queued_edit = self.composer.finish_queued_message_edit();
                if finished_queued_edit {
                    self.sync_composer_queue_edits(app_server);
                    return Ok(false);
                }
                let prompt = self.composer.submission_text();
                // Some terminals deliver file drops as ordinary keystrokes.
                if let Some(paths) = super::media_attachment::dropped_paths(&prompt) {
                    match self.attach_media_paths(paths).await {
                        Ok(()) => self.composer.clear_text(),
                        Err(error) => self.command_feedback("Attachment failed", error.to_string()),
                    }
                    return Ok(false);
                }
                let prompt_is_empty = prompt.trim().is_empty() && !self.composer.has_attachments();
                if prompt_is_empty
                    && self.active_turn_id.is_none()
                    && self.composer.has_queued_messages()
                {
                    self.start_queued_message(app_server);
                    return Ok(false);
                }
                if prompt_is_empty && self.dashboard_visible {
                    match self.dashboard_route {
                        DashboardRoute::Sessions => self.session_list.focused = true,
                        DashboardRoute::Agents => self.agents_focused = true,
                        DashboardRoute::Settings => {
                            self.settings.focused = true;
                            self.settings.reveal_selection.set(true);
                        }
                        DashboardRoute::Status => {}
                    }
                    if self.dashboard_focused() {
                        self.dashboard_scroll.set(0);
                        return Ok(false);
                    }
                }
                if !prompt_is_empty {
                    if let Some(command) =
                        LocalSlashCommand::parse_for_session(&prompt, self.bridged.is_some())
                    {
                        let outcome = self
                            .run_local_slash_command(command, prompt, config, app_server)
                            .await?;
                        return Ok(outcome == LocalSlashCommandOutcome::Exit);
                    } else if let Some(command) = ShellCommand::parse(&prompt) {
                        self.start_shell_command(command, prompt);
                    } else if self.active_turn_id.is_some() {
                        self.steer_active_turn(app_server, prompt).await?;
                    } else {
                        self.submit_prompt(app_server, prompt);
                    }
                }
                Ok(false)
            }
            KeyCode::Up if key.modifiers == KeyModifiers::NONE => {
                self.move_composer_up(composer_navigation_layout);
                Ok(false)
            }
            KeyCode::Down if key.modifiers == KeyModifiers::NONE => {
                self.move_composer_down(composer_navigation_layout);
                Ok(false)
            }
            KeyCode::Up => {
                self.composer.move_up_or_recall_history();
                Ok(false)
            }
            KeyCode::Down => {
                self.composer.move_down_or_recall_history();
                Ok(false)
            }
            KeyCode::PageUp => {
                self.scroll_transcript_up(TRANSCRIPT_PAGE_SCROLL_STEP);
                Ok(false)
            }
            KeyCode::PageDown => {
                self.scroll_transcript_down(TRANSCRIPT_PAGE_SCROLL_STEP);
                Ok(false)
            }
            KeyCode::Home => {
                if key.modifiers.contains(KeyModifiers::CONTROL) {
                    self.scroll_transcript_to_top();
                }
                Ok(false)
            }
            KeyCode::End => {
                if key.modifiers.contains(KeyModifiers::CONTROL) {
                    self.scroll_transcript_to_bottom();
                }
                Ok(false)
            }
            KeyCode::Tab => {
                self.slash_command_popup.reset();
                if self.composer.queued_edit_position().is_some()
                    && key_hint::plain(KeyCode::Tab).is_press(key)
                {
                    self.composer.finish_queued_message_edit();
                    self.sync_composer_queue_edits(app_server);
                } else if self.active_turn_id.is_some()
                    && key_hint::plain(KeyCode::Tab).is_press(key)
                {
                    self.queue_current_message(app_server);
                } else {
                    let result = self.composer.insert_str("    ");
                    self.report_composer_insert(result);
                }
                Ok(false)
            }
            KeyCode::BackTab => {
                self.slash_command_popup.reset();
                let result = self.composer.insert_str("    ");
                self.report_composer_insert(result);
                Ok(false)
            }
            KeyCode::Char(_)
            | KeyCode::Backspace
            | KeyCode::Left
            | KeyCode::Right
            | KeyCode::Delete
            | KeyCode::Insert
            | KeyCode::F(_)
            | KeyCode::Null
            | KeyCode::CapsLock
            | KeyCode::ScrollLock
            | KeyCode::NumLock
            | KeyCode::PrintScreen
            | KeyCode::Pause
            | KeyCode::Menu
            | KeyCode::KeypadBegin
            | KeyCode::Media(_)
            | KeyCode::Modifier(_) => Ok(false),
        }
    }
}
