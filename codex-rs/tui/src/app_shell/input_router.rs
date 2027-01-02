//! Ordered dispatch of key events for the shell.
//!
//! `handle_key_with_composer_layout_and_transcript_copy` is the single ordered list of stages.
//! Each stage either consumes the key or passes it on, so moving one changes which surface wins.
//! The child modules own the rules inside a stage.

use super::ShellState;
use super::TRANSCRIPT_SELECTION_STEP;
use super::backend::AppShellBackend;
use super::composer_navigation::ComposerNavigationLayout;
use super::navigation::DashboardRoute;
use super::transcript_copy::response_ordinal_from_alt_key;
use crate::key_hint;
use crate::legacy_core::config::Config;
use color_eyre::Result;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyEventKind;
use crossterm::event::KeyModifiers;
use ratatui::layout::Rect;

use super::keybindings::ResolvedKey;
use crate::keymap::KeymapContext;

mod active_route;
mod composer_keys;
mod dashboard_keys;
pub(super) use active_route::ActiveInputRoute;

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
        if self.focused_dashboard_pane() == Some(DashboardRoute::Sessions)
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
        if self.has_pending_interactive_request()
            && self
                .handle_dashboard_key_during_request(key, config, app_server)
                .await?
        {
            return Ok(false);
        }
        if let Some(pending) = self.pending_user_input.as_mut() {
            pending.snooze_auto_resolution();
        }
        if key.kind == KeyEventKind::Repeat && !self.accepts_repeat(key) {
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
        if self.handle_dashboard_route_key(key, app_server)
            || self.handle_queued_message_key(key, app_server)
        {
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
        if self
            .handle_dashboard_pane_key(key, config, app_server)
            .await?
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
        self.handle_composer_key(key, composer_navigation_layout, config, app_server)
            .await
    }
}
