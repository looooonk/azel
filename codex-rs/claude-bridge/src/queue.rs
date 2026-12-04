//! Azel's message queue and settings changes for Claude Code sessions.
//!
//! Claude Code adds a message sent mid-turn to the running turn, so Azel
//! holds queued messages itself and sends each one when the turn before it
//! ends, matching how queued messages behave in Codex sessions.

use crate::BridgeError;
use crate::ClaudeHost;
use crate::QueueOutcome;
use crate::live::ThreadSettings;
use crate::live::lock;
use crate::translate::PendingTurn;
use codex_app_server_protocol::QueuedSubmission;
use codex_app_server_protocol::Turn;
use codex_app_server_protocol::UserInput;

impl ClaudeHost {
    /// Lists a session's queued messages, oldest first.
    ///
    /// # Errors
    ///
    /// Fails when the session is unknown.
    pub fn queue_list(&self, thread_id: &str) -> Result<Vec<QueuedSubmission>, BridgeError> {
        let live = self.live(thread_id)?;
        let shared = lock(&live.shared);
        Ok(shared
            .translator
            .queued()
            .map(PendingTurn::submission)
            .collect())
    }

    /// Queues a message, or starts it at once when no turn is running.
    ///
    /// # Errors
    ///
    /// Fails when the session is unknown or Claude Code cannot start.
    pub async fn queue_add(
        &self,
        thread_id: &str,
        input: Vec<UserInput>,
        client_id: String,
    ) -> Result<QueueOutcome, BridgeError> {
        let live = self.live(thread_id)?;
        let pending = PendingTurn::new(input, client_id, ThreadSettings::default());
        let interrupts = live.interrupts();
        {
            let mut state = lock(&live.shared);
            if !state.translator.reserve_turn(&pending) {
                let submission = pending.submission();
                let events = state.translator.enqueue(pending);
                state.emit(events);
                return Ok(QueueOutcome::Queued(submission));
            }
        }
        let turn = self.deliver(&live, &pending, interrupts).await?;
        Ok(QueueOutcome::Started(Box::new(turn)))
    }

    /// Replaces a queued message.
    ///
    /// # Errors
    ///
    /// Fails when the session or message is unknown.
    pub fn queue_update(
        &self,
        thread_id: &str,
        submission_id: &str,
        input: Vec<UserInput>,
    ) -> Result<QueuedSubmission, BridgeError> {
        let live = self.live(thread_id)?;
        let updated = lock(&live.shared)
            .translator
            .update_queued(submission_id, input);
        let (submission, event) =
            updated.ok_or_else(|| BridgeError::UnknownSession(submission_id.to_string()))?;
        live.emit(vec![event]);
        Ok(submission)
    }

    /// Removes a queued message. Returns whether it was still queued.
    ///
    /// # Errors
    ///
    /// Fails when the session is unknown.
    pub fn queue_delete(&self, thread_id: &str, submission_id: &str) -> Result<bool, BridgeError> {
        let live = self.live(thread_id)?;
        let deleted = lock(&live.shared).translator.delete_queued(submission_id);
        Ok(deleted.map(|event| live.emit(vec![event])).is_some())
    }

    /// Reorders queued messages.
    ///
    /// # Errors
    ///
    /// Fails when the session is unknown.
    pub fn queue_reorder(
        &self,
        thread_id: &str,
        submission_ids: &[String],
    ) -> Result<(), BridgeError> {
        let live = self.live(thread_id)?;
        let event = lock(&live.shared).translator.reorder_queued(submission_ids);
        live.emit(vec![event]);
        Ok(())
    }

    /// Starts the oldest queued message now, such as after Claude Code
    /// exited and left messages queued. A message that cannot be sent stays
    /// at the front of the queue.
    ///
    /// # Errors
    ///
    /// Fails while a turn runs, when nothing is queued, or when Claude Code
    /// cannot start.
    pub async fn queue_start(&self, thread_id: &str) -> Result<Turn, BridgeError> {
        let live = self.live(thread_id)?;
        let interrupts = live.interrupts();
        let pending = lock(&live.shared)
            .translator
            .reserve_next_queued()
            .ok_or(BridgeError::Busy)?;
        self.deliver(&live, &pending, interrupts).await
    }

    /// Changes the settings later turns run with, applying them at once when
    /// the session's process is running. New sessions start with them too,
    /// once Claude Code accepts them, and the session remembers its
    /// permission mode for the next time it is opened.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code rejects a setting, which leaves the session's
    /// settings as they were.
    pub async fn update_settings(
        &self,
        thread_id: &str,
        settings: ThreadSettings,
    ) -> Result<(), BridgeError> {
        self.apply_session_settings(thread_id, settings.clone())
            .await?;
        self.save_default_settings(settings)
    }

    /// Changes the mode of this chat when entering or leaving Plan mode.
    ///
    /// # Errors
    ///
    /// Fails if the chat is no longer open or Claude Code rejects the mode.
    pub async fn set_chat_permission(
        &self,
        thread_id: &str,
        permission_mode: crate::PermissionMode,
    ) -> Result<(), BridgeError> {
        self.live(thread_id)?;
        self.apply_session_settings(
            thread_id,
            ThreadSettings {
                permission_mode: Some(permission_mode),
                ..ThreadSettings::default()
            },
        )
        .await
    }

    async fn apply_session_settings(
        &self,
        thread_id: &str,
        settings: ThreadSettings,
    ) -> Result<(), BridgeError> {
        if let Ok(live) = self.live(thread_id) {
            let previous = {
                let mut desired = lock(&live.desired);
                let previous = desired.clone();
                *desired = crate::host::merge_settings(previous.clone(), settings.clone());
                previous
            };
            if let Some(controller) = live.running_controller()
                && let Err(error) =
                    crate::live::apply_settings(&controller, &live.desired, &live.applied).await
            {
                *lock(&live.desired) = previous;
                return Err(error.into());
            }
        }
        self.save_session_permission(thread_id, settings.permission_mode)
    }
}
