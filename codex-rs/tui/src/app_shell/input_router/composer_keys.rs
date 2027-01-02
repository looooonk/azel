//! Keys the composer handles once no overlay, pane, or shortcut has claimed them.

use crate::app_shell::LocalSlashCommand;
use crate::app_shell::LocalSlashCommandOutcome;
use crate::app_shell::ShellState;
use crate::app_shell::TRANSCRIPT_PAGE_SCROLL_STEP;
use crate::app_shell::backend::AppShellBackend;
use crate::app_shell::composer_navigation::ComposerNavigationLayout;
use crate::app_shell::media_attachment::dropped_paths;
use crate::app_shell::shell_command::ShellCommand;
use crate::key_hint;
use crate::legacy_core::config::Config;
use color_eyre::Result;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;

impl ShellState {
    /// Select or reorder queued messages. Runs before transcript selection, which also uses
    /// Alt+Up and Alt+Down.
    pub(super) fn handle_queued_message_key<S>(&mut self, key: KeyEvent, app_server: &S) -> bool
    where
        S: AppShellBackend,
    {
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
            return true;
        }
        if self.composer.has_queued_messages() && (edit_previous_queued || edit_next_queued) {
            self.release_dashboard_focus();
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
            return true;
        }
        false
    }

    /// Handle a key nothing else claimed. Returns whether the shell should exit.
    pub(super) async fn handle_composer_key<S>(
        &mut self,
        key: KeyEvent,
        composer_navigation_layout: ComposerNavigationLayout,
        config: &Config,
        app_server: &mut S,
    ) -> Result<bool>
    where
        S: AppShellBackend,
    {
        match key.code {
            KeyCode::Esc => return Ok(self.confirm_exit()),
            KeyCode::Enter => return self.submit_composer(config, app_server).await,
            KeyCode::Up if key.modifiers == KeyModifiers::NONE => {
                self.move_composer_up(composer_navigation_layout);
            }
            KeyCode::Down if key.modifiers == KeyModifiers::NONE => {
                self.move_composer_down(composer_navigation_layout);
            }
            KeyCode::Up => {
                self.composer.move_up_or_recall_history();
            }
            KeyCode::Down => {
                self.composer.move_down_or_recall_history();
            }
            KeyCode::PageUp => self.scroll_transcript_up(TRANSCRIPT_PAGE_SCROLL_STEP),
            KeyCode::PageDown => self.scroll_transcript_down(TRANSCRIPT_PAGE_SCROLL_STEP),
            KeyCode::Home => {
                if key.modifiers.contains(KeyModifiers::CONTROL) {
                    self.scroll_transcript_to_top();
                }
            }
            KeyCode::End => {
                if key.modifiers.contains(KeyModifiers::CONTROL) {
                    self.scroll_transcript_to_bottom();
                }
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
            }
            KeyCode::BackTab => {
                self.slash_command_popup.reset();
                let result = self.composer.insert_str("    ");
                self.report_composer_insert(result);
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
            | KeyCode::Modifier(_) => {}
        }
        Ok(false)
    }

    /// Act on Enter: finish a queued edit, attach dropped files, resume the queue, focus the
    /// dashboard, or send the draft. Returns whether the shell should exit.
    async fn submit_composer<S>(&mut self, config: &Config, app_server: &mut S) -> Result<bool>
    where
        S: AppShellBackend,
    {
        if self.reject_oversized_composer() {
            return Ok(false);
        }
        if self.composer.finish_queued_message_edit() {
            self.sync_composer_queue_edits(app_server);
            return Ok(false);
        }
        let prompt = self.composer.submission_text();
        // Some terminals deliver file drops as ordinary keystrokes.
        if let Some(paths) = dropped_paths(&prompt) {
            match self.attach_media_paths(paths).await {
                Ok(()) => self.composer.clear_text(),
                Err(error) => self.command_feedback("Attachment failed", error.to_string()),
            }
            return Ok(false);
        }
        if prompt.trim().is_empty() && !self.composer.has_attachments() {
            if self.active_turn_id.is_none() && self.composer.has_queued_messages() {
                self.start_queued_message(app_server);
            } else if self.dashboard_visible {
                self.focus_dashboard_pane();
            }
            return Ok(false);
        }
        if let Some(command) = LocalSlashCommand::parse_for_session(&prompt, self.bridged.is_some())
        {
            let outcome = self
                .run_local_slash_command(command, prompt, config, app_server)
                .await?;
            return Ok(outcome == LocalSlashCommandOutcome::Exit);
        }
        if let Some(command) = ShellCommand::parse(&prompt) {
            self.start_shell_command(command, prompt);
        } else if self.active_turn_id.is_some() {
            self.steer_active_turn(app_server, prompt).await?;
        } else {
            self.submit_prompt(app_server, prompt);
        }
        Ok(false)
    }
}
