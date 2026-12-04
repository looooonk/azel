//! Turns the user starts, steers, or queues behind the running turn.
//!
//! A user turn is reserved first and announced only once its input reached
//! Claude Code, so a turn that could not be sent never appears in the chat
//! and never leaves the session looking busy.

use super::ActiveTurn;
use super::Translator;
use super::now_ms;
use crate::ThreadSettings;
use codex_app_server_protocol::QueuedSubmission;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::ThreadQueueChangedNotification;
use codex_app_server_protocol::UserInput;

/// A user turn that has not been sent to Claude Code yet.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct PendingTurn {
    pub(crate) id: String,
    pub(crate) input: Vec<UserInput>,
    pub(crate) client_id: String,
    /// The settings sent with the turn, applied when it starts rather than
    /// when it was queued.
    pub(crate) settings: ThreadSettings,
}

impl PendingTurn {
    pub(crate) fn new(input: Vec<UserInput>, client_id: String, settings: ThreadSettings) -> Self {
        Self {
            id: uuid::Uuid::new_v4().to_string(),
            input,
            client_id,
            settings,
        }
    }

    pub(crate) fn submission(&self) -> QueuedSubmission {
        QueuedSubmission {
            responsesapi_client_metadata: None,
            id: self.id.clone(),
            input: self.input.clone(),
            client_user_message_id: self.client_id.clone(),
        }
    }
}

/// The user turn a session is reserved for.
pub(super) struct Held {
    pending: PendingTurn,
    /// Whether the turn came off the queue, which it returns to if abandoned.
    queued: bool,
}

impl Translator {
    /// Reserves the session for a user turn that is about to be sent. Returns
    /// false when another turn is running.
    pub(crate) fn reserve_turn(&mut self, pending: &PendingTurn) -> bool {
        if self.turn.is_some() {
            return false;
        }
        self.hold(pending.clone(), /*queued*/ false);
        true
    }

    /// Reserves the session for the oldest queued turn when no turn is running.
    pub(crate) fn reserve_next_queued(&mut self) -> Option<PendingTurn> {
        if self.turn.is_some() {
            return None;
        }
        let next = self.queued.pop_front()?;
        self.hold(next.clone(), /*queued*/ true);
        Some(next)
    }

    /// Reports the reserved turn as started, with the user's message. Does
    /// nothing when no turn is waiting to be reported.
    pub(crate) fn announce_turn(&mut self) -> Vec<ServerNotification> {
        let now = now_ms();
        let Some(turn) = self.turn.as_mut() else {
            return Vec::new();
        };
        let Some(Held { pending, queued }) = turn.held.take() else {
            return Vec::new();
        };
        turn.started_at_ms = now;
        let mut events = self.turn_started(&pending.id, now);
        let user_item = ThreadItemPayload::UserMessage {
            id: format!("{}:user", pending.id),
            client_id: Some(pending.client_id),
            content: pending.input,
        };
        events.extend(self.item_started(user_item.clone()));
        events.extend(self.item_completed(user_item));
        if queued {
            events.push(self.queue_changed());
        }
        events
    }

    /// Gives up a reserved turn that was never reported, such as one Claude
    /// Code could not be sent. A turn taken off the queue returns to its
    /// front. Returns whether the turn was given up.
    pub(crate) fn abandon_turn(&mut self, id: &str) -> bool {
        let reserved = self
            .turn
            .as_ref()
            .is_some_and(|turn| turn.id == id && turn.held.is_some());
        if !reserved {
            return false;
        }
        if let Some(Held {
            pending,
            queued: true,
        }) = self.turn.take().and_then(|turn| turn.held)
        {
            self.queued.push_front(pending);
        }
        true
    }

    /// The session's status once no turn is running.
    pub(crate) fn idle(&self) -> Option<ServerNotification> {
        self.status(codex_app_server_protocol::ThreadStatus::Idle)
    }

    /// Starts a turn Azel runs without a user message, such as compaction.
    pub(crate) fn begin_command_turn(
        &mut self,
        turn_id: String,
    ) -> Option<Vec<ServerNotification>> {
        if self.turn.is_some() {
            return None;
        }
        Some(self.open_turn(turn_id))
    }

    /// Queues a user turn to run once the current turn finishes.
    pub(crate) fn enqueue(&mut self, pending: PendingTurn) -> Vec<ServerNotification> {
        self.queued.push_back(pending);
        vec![self.queue_changed()]
    }

    pub(crate) fn queued(&self) -> impl Iterator<Item = &PendingTurn> {
        self.queued.iter()
    }

    /// Replaces a queued turn's input. Returns the updated submission.
    pub(crate) fn update_queued(
        &mut self,
        id: &str,
        input: Vec<UserInput>,
    ) -> Option<(QueuedSubmission, ServerNotification)> {
        let pending = self.queued.iter_mut().find(|pending| pending.id == id)?;
        pending.input = input;
        let submission = pending.submission();
        Some((submission, self.queue_changed()))
    }

    pub(crate) fn delete_queued(&mut self, id: &str) -> Option<ServerNotification> {
        let index = self.queued.iter().position(|pending| pending.id == id)?;
        self.queued.remove(index);
        Some(self.queue_changed())
    }

    /// Orders queued turns as listed; turns left out keep their order after them.
    pub(crate) fn reorder_queued(&mut self, ids: &[String]) -> ServerNotification {
        let mut remaining: Vec<PendingTurn> = self.queued.drain(..).collect();
        for id in ids {
            if let Some(index) = remaining.iter().position(|pending| &pending.id == id) {
                self.queued.push_back(remaining.remove(index));
            }
        }
        self.queued.extend(remaining);
        self.queue_changed()
    }

    /// A message the user sent into a running turn, once Claude Code has it.
    pub(crate) fn steered(
        &self,
        turn_id: &str,
        input: Vec<UserInput>,
        client_id: String,
    ) -> Vec<ServerNotification> {
        let item = ThreadItemPayload::UserMessage {
            id: format!("{turn_id}:{client_id}"),
            client_id: Some(client_id),
            content: input,
        };
        let now = now_ms();
        let mut events = vec![ServerNotification::ItemStarted(
            codex_app_server_protocol::ItemStartedNotification {
                item: codex_app_server_protocol::ThreadItem {
                    payload: item.clone(),
                    started_at_ms: Some(now),
                    completed_at_ms: None,
                },
                thread_id: self.thread_id.clone(),
                turn_id: turn_id.to_string(),
                started_at_ms: now,
            },
        )];
        events.extend(self.item_completed_in(turn_id, item));
        events
    }

    pub(super) fn queue_changed(&self) -> ServerNotification {
        ServerNotification::ThreadQueueChanged(ThreadQueueChangedNotification {
            thread_id: self.thread_id.clone(),
        })
    }

    fn hold(&mut self, pending: PendingTurn, queued: bool) {
        let mut turn = ActiveTurn::new(pending.id.clone(), now_ms());
        turn.held = Some(Held { pending, queued });
        self.turn = Some(turn);
    }
}
