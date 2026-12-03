//! Turns the user starts, steers, or queues behind the running turn.

use super::Translator;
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
}

impl PendingTurn {
    pub(crate) fn submission(&self) -> QueuedSubmission {
        QueuedSubmission {
            responsesapi_client_metadata: None,
            id: self.id.clone(),
            input: self.input.clone(),
            client_user_message_id: self.client_id.clone(),
        }
    }
}

impl Translator {
    /// Starts a user turn. Returns `None` when another turn is running.
    pub(crate) fn begin_turn(&mut self, pending: &PendingTurn) -> Option<Vec<ServerNotification>> {
        if self.turn.is_some() {
            return None;
        }
        Some(self.start_turn(pending))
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

    /// Starts the oldest queued turn when no turn is running.
    pub(crate) fn start_next_queued(&mut self) -> Option<(PendingTurn, Vec<ServerNotification>)> {
        if self.turn.is_some() {
            return None;
        }
        let next = self.queued.pop_front()?;
        let mut events = self.start_turn(&next);
        events.push(self.queue_changed());
        Some((next, events))
    }

    /// Adds a message the user sent into the running turn.
    pub(crate) fn steer(
        &mut self,
        input: Vec<UserInput>,
        client_id: String,
    ) -> Option<(String, Vec<ServerNotification>)> {
        let turn_id = self.turn.as_ref()?.id.clone();
        let item = ThreadItemPayload::UserMessage {
            id: format!("{turn_id}:{client_id}"),
            client_id: Some(client_id),
            content: input,
        };
        let mut events = self.item_started(item.clone());
        events.extend(self.item_completed(item));
        Some((turn_id, events))
    }

    fn start_turn(&mut self, pending: &PendingTurn) -> Vec<ServerNotification> {
        let mut events = self.open_turn(pending.id.clone());
        let user_item = ThreadItemPayload::UserMessage {
            id: format!("{}:user", pending.id),
            client_id: Some(pending.client_id.clone()),
            content: pending.input.clone(),
        };
        events.extend(self.item_started(user_item.clone()));
        events.extend(self.item_completed(user_item));
        events
    }

    fn queue_changed(&self) -> ServerNotification {
        ServerNotification::ThreadQueueChanged(ThreadQueueChangedNotification {
            thread_id: self.thread_id.clone(),
        })
    }
}
