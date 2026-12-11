//! Turns the user starts, steers, or queues behind the running turn.
//!
//! A user turn is reserved first and announced only once Antigravity is
//! ready for it, so a turn that could not be sent never appears in the chat
//! and never leaves the session looking busy.

use super::ActiveTurn;
use super::Translator;
use super::finished;
use super::turns::now_ms;
use crate::AntigravitySettings;
use codex_app_server_protocol::QueuedSubmission;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::ThreadQueueChangedNotification;
use codex_app_server_protocol::ThreadStatus;
use codex_app_server_protocol::ThreadStatusChangedNotification;
use codex_app_server_protocol::TurnStartedNotification;
use codex_app_server_protocol::TurnStatus;
use codex_app_server_protocol::UserInput;
use codex_app_server_protocol::WarningNotification;

/// A user message that has not been sent to Antigravity yet.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct PendingTurn {
    /// The queue's ID for the message.
    pub(crate) id: String,
    pub(crate) input: Vec<UserInput>,
    pub(crate) client_id: String,
    /// The settings sent with the message, applied when it is sent rather
    /// than when it was queued.
    pub(crate) settings: AntigravitySettings,
}

impl PendingTurn {
    pub(crate) fn new(
        input: Vec<UserInput>,
        client_id: String,
        settings: AntigravitySettings,
    ) -> Self {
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
    /// Reserves the session for a user turn that is about to be sent.
    /// Returns the turn's ID, or `None` when another turn is running.
    pub(crate) fn reserve_turn(&mut self, pending: &PendingTurn) -> Option<String> {
        if self.turn.is_some() {
            return None;
        }
        Some(self.hold(pending.clone(), /*queued*/ false))
    }

    /// Reserves the session for the oldest queued turn when no turn runs.
    pub(crate) fn reserve_next_queued(&mut self) -> Option<PendingTurn> {
        if self.turn.is_some() {
            return None;
        }
        let next = self.queued.pop_front()?;
        self.hold(next.clone(), /*queued*/ true);
        Some(next)
    }

    /// Reports the reserved turn as started, with the user's message.
    pub(crate) fn announce_turn(&mut self) -> Vec<ServerNotification> {
        let now = now_ms();
        let Some(turn) = self.turn.as_mut() else {
            return Vec::new();
        };
        let Some(Held { pending, queued }) = turn.held.take() else {
            return Vec::new();
        };
        turn.started_at_ms = now;
        turn.prompts = 1;
        let item = ThreadItemPayload::UserMessage {
            id: format!("{}:user", turn.id),
            client_id: Some(pending.client_id),
            content: pending.input,
        };
        turn.items.push(finished(item.clone()));
        let mut record = turn.record(TurnStatus::InProgress);
        record.items = Vec::new();
        let mut events = vec![
            ServerNotification::TurnStarted(TurnStartedNotification {
                thread_id: self.thread_id.clone(),
                turn: record,
            }),
            ServerNotification::ThreadStatusChanged(ThreadStatusChangedNotification {
                thread_id: self.thread_id.clone(),
                status: ThreadStatus::Active {
                    active_flags: Vec::new(),
                },
            }),
        ];
        events.extend(self.activity(super::TurnModelActivity::Generating));
        events.extend(self.item_started(item.clone()));
        events.extend(self.item_completed(item));
        if queued {
            events.push(self.queue_changed());
        }
        events
    }

    /// Gives up a reserved turn that was never reported, such as one
    /// Antigravity could not take. A turn taken off the queue returns to its
    /// front.
    pub(crate) fn abandon_turn(&mut self, id: &str) -> Vec<ServerNotification> {
        let reserved = self
            .turn
            .as_ref()
            .is_some_and(|turn| turn.id == id && turn.held.is_some());
        if !reserved {
            return Vec::new();
        }
        match self.turn.take().and_then(|turn| turn.held) {
            Some(Held {
                pending,
                queued: true,
            }) => {
                self.queued.push_front(pending);
                vec![self.queue_changed()]
            }
            Some(_) | None => Vec::new(),
        }
    }

    /// Gives up whichever turn is reserved but not reported yet.
    pub(crate) fn abandon_reserved(&mut self) -> Vec<ServerNotification> {
        match self.reserved_turn_id().map(str::to_string) {
            Some(id) => self.abandon_turn(&id),
            None => Vec::new(),
        }
    }

    /// The turn the session is reserved for, before its start is reported.
    pub(crate) fn reserved_turn_id(&self) -> Option<&str> {
        self.turn
            .as_ref()
            .filter(|turn| turn.held.is_some())
            .map(|turn| turn.id.as_str())
    }

    /// Reports that the next queued message could not be sent, which leaves
    /// it queued and the session idle.
    pub(crate) fn queue_stalled(&self, reason: &str) -> Vec<ServerNotification> {
        vec![
            ServerNotification::Warning(WarningNotification {
                thread_id: Some(self.thread_id.clone()),
                message: format!("Azel could not send the next queued message: {reason}"),
            }),
            ServerNotification::ThreadStatusChanged(ThreadStatusChangedNotification {
                thread_id: self.thread_id.clone(),
                status: ThreadStatus::Idle,
            }),
        ]
    }

    /// Adds a message to the running turn, to be sent once the reply in
    /// progress ends. Returns the turn's ID, or the message back when no
    /// turn is running.
    pub(crate) fn steer(&mut self, pending: PendingTurn) -> Result<String, PendingTurn> {
        match self.turn.as_mut().filter(|turn| turn.held.is_none()) {
            Some(turn) => {
                turn.steers.push_back(pending);
                Ok(turn.id.clone())
            }
            None => Err(pending),
        }
    }

    /// Reports a steering message as part of the running turn, once it is
    /// sent.
    pub(crate) fn announce_steer(&mut self, pending: PendingTurn) -> Vec<ServerNotification> {
        let Some(turn) = self.turn.as_mut() else {
            return Vec::new();
        };
        let item = ThreadItemPayload::UserMessage {
            id: format!("{}:user{}", turn.id, turn.prompts),
            client_id: Some(pending.client_id),
            content: pending.input,
        };
        turn.prompts += 1;
        turn.items.push(finished(item.clone()));
        let mut events = self.item_started(item.clone());
        events.extend(self.item_completed(item));
        events
    }

    /// Queues a user turn to run once the current turn finishes.
    pub(crate) fn enqueue(&mut self, pending: PendingTurn) -> ServerNotification {
        self.queued.push_back(pending);
        self.queue_changed()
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

    pub(super) fn queue_changed(&self) -> ServerNotification {
        ServerNotification::ThreadQueueChanged(ThreadQueueChangedNotification {
            thread_id: self.thread_id.clone(),
        })
    }

    fn hold(&mut self, pending: PendingTurn, queued: bool) -> String {
        let id = self.next_turn_id();
        let mut turn = ActiveTurn::new(id.clone(), now_ms());
        turn.held = Some(Held { pending, queued });
        self.turn = Some(turn);
        id
    }
}
