//! Submitting prompts, starting, steering, and interrupting turns, and answering approvals and questions.

use super::LocalSlashCommandOutcome;
use super::ShellState;
use super::TRANSCRIPT_PAGE_SCROLL_STEP;
use super::TranscriptKind;
use super::TranscriptLine;
use super::approval::ApprovalAction;
use super::backend::AppShellBackend;
use super::backend::AppShellTurnStart;
use super::backend::AppShellTurnSteer;
use super::backend_actions::ActionGroup;
use super::backend_actions::BackendActionResult;
use super::backend_actions::TurnSubmission;
use super::elicitation::ElicitationChoice;
use super::format_user_inputs;
use super::is_composer_newline_key;
use super::login_method_availability::LoginMethodAvailability;
use super::rewind;
use super::slash_commands::LocalSlashCommand;
use crate::app_server_session::TurnPermissionsOverride;
use crate::legacy_core::config::Config;
use crate::text_input::text_input_action_from_key;
use codex_app_server_protocol::UserInput;
use color_eyre::Result;
use color_eyre::eyre::WrapErr;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;

impl ShellState {
    pub(super) async fn run_local_slash_command<S>(
        &mut self,
        command: LocalSlashCommand,
        prompt: String,
        config: &Config,
        app_server: &mut S,
    ) -> Result<LocalSlashCommandOutcome>
    where
        S: AppShellBackend,
    {
        self.composer.remember_submission(&prompt);
        self.composer.clear_text();
        self.slash_command_popup.reset();
        let account_change_blocked = self.active_turn_id.is_some()
            || self.has_pending_shell_command()
            || self.has_pending_backend_actions()
            || self.composer.has_queued_messages();
        let outcome = match command {
            LocalSlashCommand::Workspace(command, args) => {
                if let Err(error) = self
                    .run_workspace_command(command, &args, config, app_server)
                    .await
                {
                    self.command_feedback("Command error", format!("{error:#}"));
                }
                if self.pending_update_action.is_some() {
                    LocalSlashCommandOutcome::Exit
                } else {
                    LocalSlashCommandOutcome::Continue
                }
            }
            LocalSlashCommand::Clear => {
                self.clear_visible_transcript();
                LocalSlashCommandOutcome::Continue
            }
            LocalSlashCommand::Copy(request) => {
                self.copy_response_request_with(request, crate::clipboard_copy::copy_to_clipboard);
                LocalSlashCommandOutcome::Continue
            }
            LocalSlashCommand::Exit if self.side_parent.is_some() => {
                self.return_from_side(app_server).await?;
                LocalSlashCommandOutcome::Continue
            }
            LocalSlashCommand::Exit => LocalSlashCommandOutcome::Exit,
            LocalSlashCommand::Goal(command) => {
                self.run_goal_slash_command(command, app_server).await;
                LocalSlashCommandOutcome::Continue
            }
            LocalSlashCommand::Login => {
                if account_change_blocked {
                    self.show_hint("finish active work before logging in");
                } else {
                    let login_methods = if app_server.uses_remote_workspace() {
                        LoginMethodAvailability::connected_workspace()
                    } else {
                        LoginMethodAvailability::from_auth_config(&config.auth_config())
                    };
                    self.open_account_auth(login_methods);
                }
                LocalSlashCommandOutcome::Continue
            }
            LocalSlashCommand::Logout => {
                if account_change_blocked {
                    self.show_hint("finish active work before logging out");
                    LocalSlashCommandOutcome::Continue
                } else {
                    match app_server.logout_account().await {
                        Ok(()) => {
                            self.show_hint("signed out of the shared Codex account. Use /login to sign in again");
                            LocalSlashCommandOutcome::Continue
                        }
                        Err(err) => {
                            self.command_feedback(
                                "Sign-out failed",
                                format!("Sign-out failed: {err}"),
                            );
                            LocalSlashCommandOutcome::Continue
                        }
                    }
                }
            }
            LocalSlashCommand::Vim => {
                self.request_vim_input();
                LocalSlashCommandOutcome::Continue
            }
        };
        Ok(outcome)
    }

    pub(super) fn submit_prompt<S>(&mut self, app_server: &S, prompt: String)
    where
        S: AppShellBackend,
    {
        self.start_turn(app_server, prompt, TurnSubmission::Interactive);
    }

    pub(super) fn start_turn<S>(
        &mut self,
        app_server: &S,
        prompt: String,
        submission: TurnSubmission,
    ) where
        S: AppShellBackend,
    {
        if self.reject_direct_input() {
            return;
        }
        if self.reject_oversized_input(prompt.len()) {
            return;
        }
        if self.reject_unavailable_session_action() {
            return;
        }
        if self.active_turn_id.is_some() {
            self.show_hint("wait for the current turn to finish before sending another message");
            return;
        }

        if self.reject_unsupported_attachments() {
            return;
        }
        let params = match self.turn_start_params(self.composer.submission_items(&prompt)) {
            Ok(params) => params,
            Err(error) => {
                self.push_error(error);
                return;
            }
        };
        if self.start_turn_with_ide(app_server, params, prompt, submission) {
            self.composer.clear();
        }
    }

    pub(super) fn turn_start_params(
        &self,
        items: Vec<UserInput>,
    ) -> Result<AppShellTurnStart, String> {
        let cyber_access_program = crate::daybreak::program_for_turn(
            &self.available_models,
            &self.model,
            self.model_provider_id == "openai",
            self.daybreak_enabled,
        )?;
        let client_user_message_id = format!("azel-turn-{}", uuid::Uuid::new_v4());
        Ok(AppShellTurnStart {
            cyber_access_program,
            thread_id: self.thread_id,
            client_user_message_id,
            items,
            cwd: self.cwd.clone().into(),
            permissions_override: TurnPermissionsOverride::Preserve,
            workspace_roots: self.runtime_workspace_roots.clone(),
            model: self.model.clone(),
            effort: self.reasoning_effort.clone(),
            summary: None,
            service_tier: Some(self.service_tier.clone()),
            collaboration_mode: self.collaboration_mode.as_deref().cloned(),
            personality: self.personality,
            output_schema: None,
        })
    }

    pub(super) fn complete_turn_start<S>(
        &mut self,
        app_server: &S,
        params: AppShellTurnStart,
        prompt: String,
        submission: TurnSubmission,
        result: Result<codex_app_server_protocol::TurnStartResponse>,
    ) where
        S: AppShellBackend,
    {
        let response = match result {
            Ok(response) => response,
            Err(err) => {
                self.composer.restore_failed_submission(&prompt);
                self.composer.restore_input_attachments(&params.items);
                self.report_action_error("failed to submit turn", err);
                return;
            }
        };
        self.start_automatic_title(app_server, &prompt);
        self.scroll_transcript_to_bottom();
        self.upsert_line(
            TranscriptLine::new(TranscriptKind::User, format_user_inputs(&params.items))
                .rewind_anchor(rewind::RewindAnchor {
                    before_turn_id: response.turn.id.clone(),
                })
                .item_id(params.client_user_message_id.clone()),
        );
        self.composer.remember_submission(&prompt);
        if self.last_finished_turn.as_deref() != Some(&response.turn.id) {
            if self.active_turn_id.as_deref() != Some(&response.turn.id) {
                self.status = "thinking".to_string();
                self.clear_streaming_assistant();
                self.record_active_turn_started(response.turn.id.clone());
            }
            self.record_safety_buffering_turn(response.turn.id, params);
        }
        if submission == TurnSubmission::Initial {
            self.start_initial_goal_hydration(app_server);
        }
    }

    pub(super) async fn interrupt_active_turn<S>(&mut self, app_server: &mut S) -> Result<()>
    where
        S: AppShellBackend,
    {
        let Some(turn_id) = self.active_turn_id.clone() else {
            self.show_hint("no active turn to interrupt");
            return Ok(());
        };
        app_server
            .turn_interrupt(self.thread_id, turn_id.clone())
            .await
            .wrap_err("failed to interrupt active turn")?;
        self.status = "interrupted".to_string();
        self.record_decision("turn", "interrupted", &turn_id);
        Ok(())
    }

    pub(super) async fn steer_active_turn<S>(
        &mut self,
        app_server: &mut S,
        prompt: String,
    ) -> Result<()>
    where
        S: AppShellBackend,
    {
        if self.reject_direct_input() || self.reject_unavailable_session_action() {
            return Ok(());
        }
        if self.reject_oversized_input(prompt.len()) {
            return Ok(());
        }
        let Some(turn_id) = self.active_turn_id.clone() else {
            self.submit_prompt(app_server, prompt);
            return Ok(());
        };
        if self.reject_unsupported_attachments() {
            return Ok(());
        }
        let items = self.composer.submission_items(&prompt);
        if self.prepare_ide_steer(
            AppShellTurnSteer {
                thread_id: self.thread_id,
                turn_id: turn_id.clone(),
                client_user_message_id: format!("azel-steer-{}", uuid::Uuid::new_v4()),
                items: items.clone(),
            },
            prompt.clone(),
        ) {
            return Ok(());
        }
        let display_text = format_user_inputs(&items);
        let client_user_message_id = format!("azel-steer-{}", uuid::Uuid::new_v4());
        app_server
            .turn_steer(AppShellTurnSteer {
                thread_id: self.thread_id,
                turn_id,
                client_user_message_id: client_user_message_id.clone(),
                items,
            })
            .await
            .wrap_err("failed to steer active turn")?;
        self.scroll_transcript_to_bottom();
        self.push_user_with_client_id(display_text, client_user_message_id);
        self.composer.remember_submission(&prompt);
        self.composer.clear();
        self.status = "thinking".to_string();
        Ok(())
    }

    pub(super) fn resolve_pending_approval<S>(
        &mut self,
        app_server: &S,
        option_index: usize,
    ) -> Result<()>
    where
        S: AppShellBackend,
    {
        let Some(pending) = self.pending_approval.as_ref() else {
            return Ok(());
        };
        let request_id = pending.request_id();
        let result = pending.result(option_index)?;
        let request = app_server.resolve_server_request_in_background(request_id.clone(), result);
        self.start_backend_action(ActionGroup::Approval, "resolving approval", async move {
            BackendActionResult::Approval {
                request_id,
                result: request.await,
            }
        });
        Ok(())
    }

    pub(super) async fn handle_pending_approval_action<S>(
        &mut self,
        app_server: &mut S,
        action: ApprovalAction,
    ) -> Result<()>
    where
        S: AppShellBackend,
    {
        match action {
            ApprovalAction::Choose(option_index) => {
                self.resolve_pending_approval(app_server, option_index)
            }
            ApprovalAction::Select(direction) => {
                if let Some(pending) = &mut self.pending_approval {
                    pending.move_selection(direction);
                }
                Ok(())
            }
            ApprovalAction::ScrollUp => {
                if let Some(pending) = &mut self.pending_approval {
                    pending.scroll_up(/*amount*/ 1);
                }
                Ok(())
            }
            ApprovalAction::ScrollDown => {
                if let Some(pending) = &mut self.pending_approval {
                    pending.scroll_down(/*amount*/ 1);
                }
                Ok(())
            }
            ApprovalAction::PageUp => {
                if let Some(pending) = &mut self.pending_approval {
                    pending.scroll_up(/*amount*/ 5);
                }
                Ok(())
            }
            ApprovalAction::PageDown => {
                if let Some(pending) = &mut self.pending_approval {
                    pending.scroll_down(/*amount*/ 5);
                }
                Ok(())
            }
        }
    }

    pub(super) async fn handle_user_input_key<S>(
        &mut self,
        key: KeyEvent,
        app_server: &mut S,
    ) -> Result<bool>
    where
        S: AppShellBackend,
    {
        if self.pending_elicitation.is_some()
            && key.modifiers == KeyModifiers::CONTROL
            && key.code == KeyCode::Char('d')
        {
            self.resolve_pending_elicitation(app_server, ElicitationChoice::Decline)
                .await?;
            return Ok(false);
        }
        if self.pending_elicitation.is_some() && key.code == KeyCode::Esc {
            self.resolve_pending_elicitation(app_server, ElicitationChoice::Cancel)
                .await?;
            return Ok(false);
        }
        if let Some(action) = text_input_action_from_key(key) {
            self.composer.apply_text_input_action(action);
            return Ok(false);
        }

        match key.code {
            KeyCode::Esc => Ok(false),
            KeyCode::Enter => {
                if is_composer_newline_key(key) {
                    let result = self.composer.insert_newline();
                    self.report_composer_insert(result);
                    return Ok(false);
                }
                if self.reject_oversized_composer() {
                    return Ok(false);
                }
                self.resolve_pending_elicitation(app_server, ElicitationChoice::Accept)
                    .await?;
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
            KeyCode::Char(ch) => {
                if key.modifiers.is_empty() || key.modifiers == KeyModifiers::SHIFT {
                    let result = self.composer.insert_char(ch);
                    self.report_composer_insert(result);
                }
                Ok(false)
            }
            KeyCode::Tab | KeyCode::BackTab => {
                let result = self.composer.insert_str("    ");
                self.report_composer_insert(result);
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
            KeyCode::Backspace
            | KeyCode::Left
            | KeyCode::Right
            | KeyCode::Home
            | KeyCode::End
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
