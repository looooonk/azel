//! Turns, interrupts, prompts, and control requests for open sessions.

use super::BridgeError;
use super::ClaudeHost;
use super::merge_settings;
use super::pending_turn;
use crate::approvals;
use crate::live::LiveSession;
use crate::live::ThreadSettings;
use crate::live::lock;
use crate::translate::PendingTurn;
use azel_claude_code::protocol::ClaudeRequest;
use azel_claude_code::protocol::PermissionDecision;
use codex_app_server_protocol::RequestId;
use codex_app_server_protocol::Turn;
use codex_app_server_protocol::UserInput;

impl ClaudeHost {
    /// Starts a user turn, or queues it behind the running turn.
    ///
    /// # Errors
    ///
    /// Fails when the session is unknown or Claude Code cannot start.
    pub async fn start_turn(
        &self,
        thread_id: &str,
        input: Vec<UserInput>,
        client_id: String,
        settings: ThreadSettings,
    ) -> Result<Turn, BridgeError> {
        let live = self.live(thread_id)?;
        {
            let mut desired = lock(&live.desired);
            *desired = merge_settings(desired.clone(), settings);
        }
        let pending = PendingTurn {
            id: uuid::Uuid::new_v4().to_string(),
            input,
            client_id,
        };
        let controller = live.controller(self.binary().await?).await?;
        live.apply_settings(&controller).await?;
        let started = lock(&live.shared).translator.begin_turn(&pending);
        let Some(events) = started else {
            let events = lock(&live.shared).translator.enqueue(pending.clone());
            live.emit(events);
            return Ok(pending_turn(&pending.id));
        };
        live.emit(events);
        LiveSession::send_input(&controller, &pending.input, Some(&pending.id)).await?;
        Ok(pending_turn(&pending.id))
    }

    /// Adds a message to the running turn, or starts a turn when none runs.
    ///
    /// # Errors
    ///
    /// Fails when the session is unknown or Claude Code cannot be reached.
    pub async fn steer(
        &self,
        thread_id: &str,
        input: Vec<UserInput>,
        client_id: String,
    ) -> Result<String, BridgeError> {
        let live = self.live(thread_id)?;
        let steered = lock(&live.shared)
            .translator
            .steer(input.clone(), client_id.clone());
        match (steered, live.running_controller().await) {
            (Some((turn_id, events)), Some(controller)) => {
                live.emit(events);
                LiveSession::send_input(&controller, &input, /*record_uuid*/ None).await?;
                Ok(turn_id)
            }
            _ => Ok(self
                .start_turn(thread_id, input, client_id, ThreadSettings::default())
                .await?
                .id),
        }
    }

    /// Stops the running turn.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code rejects the interrupt.
    pub async fn interrupt(&self, thread_id: &str) -> Result<(), BridgeError> {
        let live = self.live(thread_id)?;
        lock(&live.shared).translator.mark_interrupted();
        if let Some(controller) = live.running_controller().await {
            controller.interrupt().await?;
        }
        Ok(())
    }

    /// Answers a Claude Code prompt the TUI showed.
    ///
    /// # Errors
    ///
    /// Fails when the prompt is no longer waiting or the answer does not fit it.
    pub async fn resolve(
        &self,
        request_id: &RequestId,
        result: serde_json::Value,
    ) -> Result<(), BridgeError> {
        let (live, prompt) = self.take_prompt(request_id)?;
        let answer = approvals::answer(&prompt, result)?;
        let controller = live
            .running_controller()
            .await
            .ok_or(BridgeError::UnknownPrompt)?;
        controller
            .respond_to_permission(prompt.claude_request_id, answer.decision)
            .await?;
        let resumed = lock(&live.shared).translator.waiting_status(/*flag*/ None);
        live.emit(resumed.into_iter().collect());
        if let Some(mode) = answer.permission_mode {
            controller.set_permission_mode(mode.clone()).await?;
            crate::live::keep_permission_mode(&live.desired, &live.applied, mode);
        }
        Ok(())
    }

    /// Declines a Claude Code prompt without an answer.
    ///
    /// # Errors
    ///
    /// Fails when the prompt is no longer waiting.
    pub async fn reject(&self, request_id: &RequestId, message: String) -> Result<(), BridgeError> {
        let (live, prompt) = self.take_prompt(request_id)?;
        let controller = live
            .running_controller()
            .await
            .ok_or(BridgeError::UnknownPrompt)?;
        let decision = PermissionDecision::Deny {
            message,
            interrupt: false,
        };
        controller
            .respond_to_permission(prompt.claude_request_id, decision)
            .await?;
        let resumed = lock(&live.shared).translator.waiting_status(/*flag*/ None);
        live.emit(resumed.into_iter().collect());
        Ok(())
    }

    /// Compacts a session's context with Claude Code's `/compact`.
    ///
    /// # Errors
    ///
    /// Fails while a turn runs or when Claude Code cannot be reached.
    pub async fn compact(&self, thread_id: &str) -> Result<(), BridgeError> {
        let live = self.live(thread_id)?;
        let controller = live.controller(self.binary().await?).await?;
        let events = lock(&live.shared)
            .translator
            .begin_command_turn(uuid::Uuid::new_v4().to_string())
            .ok_or(BridgeError::Busy)?;
        live.emit(events);
        controller.send_text("/compact").await?;
        Ok(())
    }

    /// Sends a Claude Code control request to a session's process.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code cannot be reached or rejects the request.
    pub async fn control(
        &self,
        thread_id: &str,
        request: ClaudeRequest,
    ) -> Result<serde_json::Value, BridgeError> {
        let live = self.live_or_resume(thread_id)?;
        let controller = live.controller(self.binary().await?).await?;
        Ok(controller.request(request).await?)
    }
}
