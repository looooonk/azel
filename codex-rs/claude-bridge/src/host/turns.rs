//! Turns, interrupts, prompts, and control requests for open sessions.

use super::BridgeError;
use super::ClaudeHost;
use super::pending_turn;
use crate::approvals;
use crate::live::LiveSession;
use crate::live::ThreadSettings;
use crate::live::lock;
use crate::live::send_turn;
use crate::translate::PendingTurn;
use azel_claude_code::ClaudeCodeError;
use azel_claude_code::protocol::ClaudeRequest;
use azel_claude_code::protocol::PermissionDecision;
use codex_app_server_protocol::RequestId;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ServerRequestResolvedNotification;
use codex_app_server_protocol::Turn;
use codex_app_server_protocol::UserInput;
use std::sync::Arc;

/// Gives up a session's reserved turn when dropped, unless the turn was
/// reported as started. This covers every way sending can end early,
/// including the caller no longer waiting for it.
struct Reservation<'a> {
    live: &'a LiveSession,
    turn_id: &'a str,
}

impl Drop for Reservation<'_> {
    fn drop(&mut self) {
        if lock(&self.live.shared)
            .translator
            .abandon_turn(self.turn_id)
        {
            self.live.notify_idle();
        }
    }
}

impl ClaudeHost {
    /// Starts a user turn, or queues it behind the running turn. A queued
    /// turn's settings take effect when it starts, not while it waits.
    ///
    /// The turn is reported to the TUI only once its input reached Claude
    /// Code. When that fails, nothing was reported and the session is not
    /// left busy.
    ///
    /// # Errors
    ///
    /// Fails when the session is unknown or Claude Code cannot start, and
    /// with [`BridgeError::Cancelled`] when the user interrupted the session
    /// before the turn was sent.
    pub async fn start_turn(
        &self,
        thread_id: &str,
        input: Vec<UserInput>,
        client_id: String,
        settings: ThreadSettings,
    ) -> Result<Turn, BridgeError> {
        let live = self.live(thread_id)?;
        let pending = PendingTurn::new(input, client_id, settings);
        let interrupts = live.interrupts();
        {
            let mut state = lock(&live.shared);
            if !state.translator.reserve_turn(&pending) {
                let events = state.translator.enqueue(pending.clone());
                state.emit(events);
                return Ok(pending_turn(&pending.id));
            }
        }
        self.deliver(&live, &pending, interrupts).await
    }

    /// Sends the turn a session is reserved for and reports it as started.
    /// `interrupts` is the session's interrupt count from when the user asked
    /// for the turn.
    pub(crate) async fn deliver(
        &self,
        live: &Arc<LiveSession>,
        pending: &PendingTurn,
        interrupts: u64,
    ) -> Result<Turn, BridgeError> {
        let _reservation = Reservation {
            live,
            turn_id: &pending.id,
        };
        send_turn(
            &live.desired,
            &live.applied,
            pending,
            self.controller(live),
            || live.interrupts() != interrupts,
        )
        .await?;
        {
            let mut state = lock(&live.shared);
            let events = state.translator.announce_turn();
            state.emit(events);
        }
        self.save_choices(live);
        Ok(pending_turn(&pending.id))
    }

    /// Adds a message to the running turn, or starts a turn when none runs.
    /// The message is reported to the TUI only once Claude Code has it.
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
        let running = lock(&live.shared)
            .translator
            .running_turn_id()
            .map(str::to_string);
        let (Some(turn_id), Some(controller)) = (running, live.running_controller()) else {
            let turn = self
                .start_turn(thread_id, input, client_id, ThreadSettings::default())
                .await?;
            return Ok(turn.id);
        };
        LiveSession::send_input(&controller, &input, /*record_uuid*/ None).await?;
        let mut state = lock(&live.shared);
        let events = state.translator.steered(&turn_id, input, client_id);
        state.emit(events);
        Ok(turn_id)
    }

    /// Stops the running turn, and cancels one that has not been sent yet.
    /// A session with nothing running has nothing to stop, which is not an
    /// error.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code rejects the interrupt or does not answer it.
    /// The turn then keeps running and does not end as interrupted.
    pub async fn interrupt(&self, thread_id: &str) -> Result<(), BridgeError> {
        self.interrupt_if_current(thread_id, /*turn_id*/ None).await
    }

    /// Interrupts a specific turn, ignoring stale requests once it has finished.
    pub async fn interrupt_turn(&self, thread_id: &str, turn_id: &str) -> Result<(), BridgeError> {
        self.interrupt_if_current(thread_id, Some(turn_id)).await
    }

    async fn interrupt_if_current(
        &self,
        thread_id: &str,
        turn_id: Option<&str>,
    ) -> Result<(), BridgeError> {
        let Ok(live) = self.live(thread_id) else {
            return Ok(());
        };
        let (controller, marked) = {
            let mut state = lock(&live.shared);
            if turn_id.is_some() && state.translator.running_turn_id() != turn_id {
                return Ok(());
            }
            live.note_interrupt();
            let Some(controller) = live.running_controller() else {
                return Ok(());
            };
            // Marked first: Claude Code's result can arrive before its answer.
            (controller, state.translator.mark_interrupted())
        };
        match controller.interrupt().await {
            // A process that exited has stopped its turn too.
            Ok(()) | Err(ClaudeCodeError::SessionClosed { .. }) => Ok(()),
            Err(error) => {
                if let Some(turn_id) = marked {
                    lock(&live.shared).translator.clear_interrupted(&turn_id);
                }
                Err(error.into())
            }
        }
    }

    /// Original tool arguments for a pending one-call decision. Plan exits
    /// and questions always need user input.
    pub fn reviewable_tool(&self, request_id: &RequestId) -> Option<(String, serde_json::Value)> {
        let (live, id) = self.prompt_owner(request_id).ok()?;
        let state = lock(&live.shared);
        let prompt = state.prompts.get(&id)?;
        match prompt.kind {
            approvals::PromptKind::Command | approvals::PromptKind::FileChange => {
                Some((prompt.tool_name.clone(), prompt.input.clone()))
            }
            approvals::PromptKind::Questions(_) | approvals::PromptKind::PlanExit => None,
        }
    }

    /// Answers a Claude Code prompt the TUI showed.
    ///
    /// # Errors
    ///
    /// Fails when the prompt is no longer waiting or the answer does not fit
    /// it. An answer that does not fit leaves the prompt waiting for another.
    pub async fn resolve(
        &self,
        request_id: &RequestId,
        result: serde_json::Value,
    ) -> Result<(), BridgeError> {
        let (live, id) = self.prompt_owner(request_id)?;
        let answer = {
            let state = lock(&live.shared);
            let prompt = state.prompts.get(&id).ok_or(BridgeError::UnknownPrompt)?;
            approvals::answer(prompt, result)?
        };
        self.answer(&live, id, answer.decision).await?;
        if let (Some(mode), Some(controller)) = (answer.permission_mode, live.running_controller())
        {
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
        let (live, id) = self.prompt_owner(request_id)?;
        let decision = PermissionDecision::Deny {
            message,
            interrupt: false,
        };
        self.answer(&live, id, decision).await
    }

    /// The session that is waiting on a prompt, and the prompt's ID.
    fn prompt_owner(
        &self,
        request_id: &RequestId,
    ) -> Result<(Arc<LiveSession>, String), BridgeError> {
        let RequestId::String(id) = request_id else {
            return Err(BridgeError::UnknownPrompt);
        };
        let sessions = lock(&self.inner.sessions);
        sessions
            .values()
            .find(|live| lock(&live.shared).prompts.contains_key(id))
            .map(|live| (live.clone(), id.clone()))
            .ok_or(BridgeError::UnknownPrompt)
    }

    /// Sends the user's decision on a prompt to Claude Code. A decision that
    /// cannot be delivered withdraws the prompt, since no later one can be
    /// delivered either.
    async fn answer(
        &self,
        live: &LiveSession,
        id: String,
        decision: PermissionDecision,
    ) -> Result<(), BridgeError> {
        let prompt = lock(&live.shared)
            .prompts
            .remove(&id)
            .ok_or(BridgeError::UnknownPrompt)?;
        let delivered = match live.running_controller() {
            Some(controller) => controller
                .respond_to_permission(prompt.claude_request_id, decision)
                .await
                .map_err(BridgeError::from),
            None => Err(BridgeError::UnknownPrompt),
        };
        let mut state = lock(&live.shared);
        let mut events = Vec::new();
        if delivered.is_err() {
            events.push(ServerNotification::ServerRequestResolved(
                ServerRequestResolvedNotification {
                    thread_id: live.id.clone(),
                    request_id: RequestId::String(id),
                },
            ));
        }
        if state.prompts.is_empty() {
            events.extend(state.translator.waiting_status(/*flag*/ None));
        }
        state.emit(events);
        delivered
    }

    /// Compacts a session's context with Claude Code's `/compact`.
    ///
    /// # Errors
    ///
    /// Fails while a turn runs or when Claude Code cannot be reached.
    pub async fn compact(&self, thread_id: &str) -> Result<(), BridgeError> {
        let live = self.live(thread_id)?;
        let controller = self.controller(&live).await?;
        {
            let mut state = lock(&live.shared);
            let events = state
                .translator
                .begin_command_turn(uuid::Uuid::new_v4().to_string())
                .ok_or(BridgeError::Busy)?;
            state.emit(events);
        }
        if let Err(error) = controller.send_text("/compact").await {
            // The process is gone, and may have been before the turn opened.
            let mut state = lock(&live.shared);
            let events = state.translator.process_exited(error.to_string());
            state.emit(events);
            return Err(error.into());
        }
        Ok(())
    }

    /// Sends a Claude Code control request to a session's process. A stored
    /// session that is not open is opened for the request and closed after.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code cannot be reached or rejects the request.
    pub async fn control(
        &self,
        thread_id: &str,
        request: ClaudeRequest,
    ) -> Result<serde_json::Value, BridgeError> {
        let live = self.borrow(thread_id)?;
        let controller = self.controller(&live).await?;
        Ok(controller.request(request).await?)
    }
}

#[cfg(test)]
#[path = "turns_tests.rs"]
mod tests;
