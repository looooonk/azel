//! The task that reads one Claude Code process's output for a session.

use super::Shared;
use super::keep_permission_mode;
use super::lock;
use super::send_turn;
use crate::BridgeError;
use crate::ThreadSettings;
use crate::approvals;
use crate::approvals::Prompt;
use crate::translate::PendingTurn;
use azel_claude_code::ClaudeCodeController;
use azel_claude_code::ClaudeCodeSession;
use azel_claude_code::protocol::HostRequest;
use azel_claude_code::protocol::OutputMessage;
use azel_claude_code::protocol::PermissionRequest;
use azel_claude_code::protocol::SystemMessage;
use codex_app_server_protocol::RequestId;
use codex_app_server_protocol::ThreadActiveFlag;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;
use tokio::sync::Notify;
use tokio::sync::oneshot;

/// What a session's reader task shares with the session.
pub(super) struct Reader {
    pub(super) shared: Arc<Mutex<Shared>>,
    pub(super) desired: Arc<Mutex<ThreadSettings>>,
    pub(super) applied: Arc<Mutex<ThreadSettings>>,
    pub(super) controller: ClaudeCodeController,
    pub(super) alive: Arc<AtomicBool>,
    pub(super) idle: Arc<Notify>,
}

/// Reads one process's output until it exits or Azel stops it. Returning
/// means the process has exited.
pub(super) async fn read_session(
    mut session: ClaudeCodeSession,
    mut stopped: oneshot::Receiver<()>,
    reader: Reader,
) {
    loop {
        let message = tokio::select! {
            message = session.next_message() => message,
            _ = &mut stopped => {
                reader.alive.store(false, Ordering::Release);
                if let Err(error) = session.shutdown().await {
                    tracing::warn!("Claude Code did not shut down cleanly: {error}");
                }
                return;
            }
        };
        let Some(message) = message else {
            break;
        };
        let reported_mode = match &message {
            OutputMessage::System(SystemMessage::Init(init)) => Some(&init.permission_mode),
            OutputMessage::System(SystemMessage::Status {
                permission_mode, ..
            }) => permission_mode.as_ref(),
            _ => None,
        };
        if let Some(mode) = reported_mode {
            keep_permission_mode(&reader.desired, &reader.applied, mode.clone());
        }
        match &message {
            OutputMessage::ControlRequest(request) => {
                if let HostRequest::CanUseTool(permission) = &request.request {
                    reader.prompt(&request.request_id, permission);
                }
            }
            // Claude Code withdrew a prompt, such as when its turn was stopped.
            OutputMessage::ControlCancelRequest { request_id } => {
                lock(&reader.shared).drop_prompts(|prompt| &prompt.claude_request_id == request_id)
            }
            OutputMessage::System(SystemMessage::Init(_)) => {}
            _ => reader.translate(&message).await,
        }
    }
    reader.alive.store(false, Ordering::Release);
    let reason = match session.shutdown().await {
        Ok(status) if status.success() => "Claude Code exited.".to_string(),
        Ok(status) => format!("Claude Code exited unexpectedly ({status})."),
        Err(error) => format!("Claude Code exited unexpectedly: {error}"),
    };
    let mut state = lock(&reader.shared);
    let exited = state.translator.process_exited(reason);
    state.emit(exited);
    // Nothing is left to answer the prompts that were still waiting.
    state.drop_prompts(|_| true);
    drop(state);
    reader.idle.notify_waiters();
}

impl Reader {
    /// Shows the user a permission prompt.
    fn prompt(&self, claude_request_id: &str, permission: &PermissionRequest) {
        let request_id = format!(
            "{}{}",
            approvals::CLAUDE_REQUEST_PREFIX,
            uuid::Uuid::new_v4()
        );
        let mut state = lock(&self.shared);
        let (turn_id, opened) = state.translator.current_turn();
        let (server_request, kind) = approvals::present(
            RequestId::String(request_id.clone()),
            permission,
            state.translator.thread_id(),
            &turn_id,
            state.translator.cwd(),
            crate::translate::now_ms(),
        );
        let flag = match &kind {
            approvals::PromptKind::Questions(_) | approvals::PromptKind::PlanExit => {
                ThreadActiveFlag::WaitingOnUserInput
            }
            approvals::PromptKind::Command | approvals::PromptKind::FileChange => {
                ThreadActiveFlag::WaitingOnApproval
            }
        };
        state.prompts.insert(
            request_id,
            Prompt {
                claude_request_id: claude_request_id.to_string(),
                tool_name: permission.tool_name.clone(),
                kind,
                input: permission.input.clone(),
                suggestions: permission.permission_suggestions.clone(),
            },
        );
        let waiting = state.translator.waiting_status(Some(flag));
        state.emit(opened);
        state.emit(waiting.into_iter().collect());
        state.request(server_request);
    }

    async fn translate(&self, message: &OutputMessage) {
        let next = {
            let mut state = lock(&self.shared);
            let translation = state.translator.translate(message);
            state.emit(translation.events);
            translation.send
        };
        if let Some(next) = next {
            self.start_queued(next).await;
        }
        if !lock(&self.shared).translator.is_busy() {
            self.idle.notify_waiters();
        }
    }

    /// Sends the queued turn the session was just reserved for. A turn that
    /// cannot be sent returns to the front of the queue.
    async fn start_queued(&self, next: PendingTurn) {
        let controller = async { Ok::<_, BridgeError>(self.controller.clone()) };
        let sent = send_turn(&self.desired, &self.applied, &next, controller, || false).await;
        let mut state = lock(&self.shared);
        let events = match sent {
            Ok(()) => state.translator.announce_turn(),
            Err(error) => {
                tracing::warn!("could not send a queued turn to Claude Code: {error}");
                if state.translator.abandon_turn(&next.id) {
                    state.translator.idle().into_iter().collect()
                } else {
                    Vec::new()
                }
            }
        };
        state.emit(events);
    }
}
