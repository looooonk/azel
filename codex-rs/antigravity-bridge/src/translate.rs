//! Translates an Antigravity session's ACP updates into the app-server
//! notifications both Azel interfaces already render: turn and item
//! lifecycles, streamed text, tool cards, plans, titles, and token usage.
//!
//! The same translation rebuilds a session's history from the updates
//! `session/load` replays, with its notifications discarded.

use crate::items::chunk_text;
use azel_antigravity::protocol::ContentBlock;
use azel_antigravity::protocol::SessionUpdate;
use azel_antigravity::protocol::ToolCall;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ThreadActiveFlag;
use codex_app_server_protocol::ThreadItem;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::ThreadNameUpdatedNotification;
use codex_app_server_protocol::ThreadStatus;
use codex_app_server_protocol::ThreadStatusChangedNotification;
use codex_app_server_protocol::TokenUsageBreakdown;
use codex_app_server_protocol::Turn;
use codex_app_server_protocol::TurnStatus;
use codex_app_server_protocol::UserInput;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::collections::BTreeSet;
use std::collections::HashMap;
use std::collections::HashSet;
use std::collections::VecDeque;

mod queue;
mod stream;
mod turns;

pub(crate) use queue::PendingTurn;
pub(crate) use turns::Send;
pub(crate) use turns::now_ms;

use stream::OpenText;
use stream::TextKind;
use stream::finished;

/// Per-session translation state.
pub(crate) struct Translator {
    thread_id: String,
    cwd: AbsolutePathBuf,
    /// The session's only unfinished turn. It is reserved while its message
    /// is being sent, then runs until its last prompt returns, and only then
    /// can another turn take its place.
    turn: Option<ActiveTurn>,
    /// Turns the user queued while another was running, oldest first.
    queued: VecDeque<PendingTurn>,
    /// The session's finished turns, with their items.
    history: Vec<Turn>,
    /// ACP step IDs, distinct from the presentation IDs Azel assigns on replay.
    fork_points: HashMap<String, String>,
    total: TokenUsageBreakdown,
    /// Tokens in the context window and its size, as Antigravity last said.
    context: Option<(i64, i64)>,
    /// While `session/load` replays the conversation, updates only rebuild
    /// history.
    replaying: bool,
}

struct ActiveTurn {
    id: String,
    started_at_ms: i64,
    /// The turn's items in the order they started, updated as they change.
    items: Vec<ThreadItem>,
    /// The message or thought being streamed.
    open: Option<OpenText>,
    /// Tool calls by ID, with whether their card was shown yet.
    tools: HashMap<String, (ToolCall, bool)>,
    /// Tool calls the user declined.
    declined: HashSet<String>,
    /// Tool calls waiting for the user's permission.
    waiting: BTreeSet<String>,
    /// Messages the user sent into this turn, delivered once the reply in
    /// progress ends.
    steers: VecDeque<PendingTurn>,
    /// Prompts of this turn sent so far.
    prompts: usize,
    usage: TokenUsageBreakdown,
    /// ACP has no model request events. Track overlapping foreground calls until
    /// the last one returns or new model output proves generation resumed.
    foreground_tools: HashSet<String>,
    complete_usage: bool,
    interrupted: bool,
    /// The user turn this was reserved for, until its start is reported.
    /// While set, the turn is not listed and cannot be steered or stopped.
    held: Option<queue::Held>,
}

impl Translator {
    pub(crate) fn new(thread_id: String, cwd: AbsolutePathBuf) -> Self {
        Self {
            thread_id,
            cwd,
            turn: None,
            queued: VecDeque::new(),
            history: Vec::new(),
            fork_points: HashMap::new(),
            total: turns::empty_usage(),
            context: None,
            replaying: false,
        }
    }

    pub(crate) fn cwd(&self) -> &AbsolutePathBuf {
        &self.cwd
    }

    /// Whether a turn is running or about to start.
    pub(crate) fn is_busy(&self) -> bool {
        self.turn.is_some()
    }

    /// Whether the history is still being rebuilt. Until then the turn belongs
    /// to the replay, so the session cannot take the user's messages.
    pub(crate) fn is_replaying(&self) -> bool {
        self.replaying
    }

    /// The running turn, which excludes one only reserved.
    fn running(&self) -> Option<&ActiveTurn> {
        self.turn.as_ref().filter(|turn| turn.held.is_none())
    }

    fn running_mut(&mut self) -> Option<&mut ActiveTurn> {
        self.turn.as_mut().filter(|turn| turn.held.is_none())
    }

    /// The turn Antigravity is running, which excludes one still being sent.
    pub(crate) fn running_turn_id(&self) -> Option<&str> {
        self.running().map(|turn| turn.id.as_str())
    }

    /// The session's turns, the running one last.
    pub(crate) fn turns(&self) -> Vec<Turn> {
        let mut turns = self.history.clone();
        if let Some(turn) = self.running() {
            let mut record = turn.record(TurnStatus::InProgress);
            record.items = turn.items.clone();
            turns.push(record);
        }
        turns
    }

    /// Only a finished turn can be copied. An interruption before the first
    /// chunk has no step ID, so only a full copy at the tip is safe then.
    pub(crate) fn fork_point(&self, id: &str) -> Result<Option<String>, crate::BridgeError> {
        if self.history.iter().any(|turn| turn.id == id) {
            if let Some(step) = self.fork_points.get(id) {
                return Ok(Some(step.clone()));
            }
            if !self.is_busy() && self.history.last().is_some_and(|turn| turn.id == id) {
                return Ok(None);
            }
        }
        Err(crate::BridgeError::Unsupported(
            "Antigravity has no fork point for this turn.".into(),
        ))
    }

    /// The running turn, without its items.
    pub(crate) fn current_turn(&self) -> Option<Turn> {
        self.running()
            .map(|turn| turn.record(TurnStatus::InProgress))
    }

    /// The thread's status as the session list shows it.
    pub(crate) fn status(&self) -> ThreadStatus {
        match self.running() {
            Some(turn) => ThreadStatus::Active {
                active_flags: (!turn.waiting.is_empty())
                    .then_some(ThreadActiveFlag::WaitingOnApproval)
                    .into_iter()
                    .collect(),
            },
            None => ThreadStatus::Idle,
        }
    }

    /// Translates one session update.
    pub(crate) fn update(&mut self, update: &SessionUpdate) -> Vec<ServerNotification> {
        let events = match update {
            SessionUpdate::UserMessageChunk { content } => {
                self.user_chunk(content);
                Vec::new()
            }
            SessionUpdate::AgentMessageChunk {
                content,
                message_id,
            } => self.text_chunk(TextKind::Message, content, message_id.as_deref()),
            SessionUpdate::AgentThoughtChunk {
                content,
                message_id,
            } => self.text_chunk(TextKind::Thought, content, message_id.as_deref()),
            SessionUpdate::ToolCall(call) | SessionUpdate::ToolCallUpdate(call) => {
                self.tool_update(call.clone())
            }
            SessionUpdate::Plan { entries } => self.plan(entries).into_iter().collect(),
            SessionUpdate::SessionInfoUpdate { title: Some(title) } => {
                vec![ServerNotification::ThreadNameUpdated(
                    ThreadNameUpdatedNotification {
                        thread_id: self.thread_id.clone(),
                        thread_name: Some(title.clone()),
                    },
                )]
            }
            SessionUpdate::UsageUpdate { used, size } => {
                self.context = Some((*used, *size));
                Vec::new()
            }
            SessionUpdate::SessionInfoUpdate { title: None }
            | SessionUpdate::AvailableCommandsUpdate { .. }
            | SessionUpdate::CurrentModeUpdate { .. }
            | SessionUpdate::ConfigOptionUpdate { .. }
            | SessionUpdate::Other => Vec::new(),
        };
        if self.replaying { Vec::new() } else { events }
    }

    /// Notes a permission request for a tool call, showing its card if it
    /// was not shown yet.
    pub(crate) fn permission_requested(&mut self, call: &ToolCall) -> Vec<ServerNotification> {
        let mut events = self.tool_update(call.clone());
        if let Some(turn) = self.turn.as_mut() {
            turn.waiting.insert(call.tool_call_id.clone());
        }
        events.extend(self.status_changed());
        events
    }

    /// Notes the user's answer to a permission request.
    pub(crate) fn permission_answered(
        &mut self,
        tool_call_id: &str,
        declined: bool,
    ) -> Vec<ServerNotification> {
        let Some(turn) = self.turn.as_mut() else {
            return Vec::new();
        };
        if declined {
            turn.declined.insert(tool_call_id.to_string());
        }
        if !turn.waiting.remove(tool_call_id) {
            return Vec::new();
        }
        self.status_changed().into_iter().collect()
    }

    fn user_chunk(&mut self, content: &ContentBlock) {
        // Live turns report the user's message themselves; only a replay
        // tells where one turn ends and the next begins.
        if !self.replaying {
            return;
        }
        let text = chunk_text(content);
        let continues = self.turn.as_ref().is_some_and(|turn| {
            turn.open.is_none() && turn.items.len() == 1 && turn.tools.is_empty()
        });
        if !continues {
            self.end_replayed_turn();
            self.ensure_replay_turn();
        }
        let Some(turn) = self.turn.as_mut() else {
            return;
        };
        match turn.items.first_mut().map(|item| &mut item.payload) {
            Some(ThreadItemPayload::UserMessage { content, .. }) => {
                if let Some(UserInput::Text { text: existing, .. }) = content.last_mut() {
                    existing.push_str(&text);
                }
            }
            _ => {
                let content = vec![UserInput::Text {
                    text,
                    text_elements: Vec::new(),
                }];
                let item = turn.user_item(/*client_id*/ None, content);
                turn.items.push(finished(item));
            }
        }
    }

    /// Replayed output before any user message, such as from a conversation
    /// that began elsewhere, still needs a turn to belong to.
    fn ensure_replay_turn(&mut self) {
        if self.replaying && self.turn.is_none() {
            self.turn = Some(ActiveTurn::new(self.next_turn_id(), now_ms()));
        }
    }

    /// Turn IDs count the finished turns before them, so an abandoned
    /// reservation leaves no gap for the next turn.
    fn next_turn_id(&self) -> String {
        format!("{}:t{}", self.thread_id, self.history.len())
    }

    fn status_changed(&self) -> Option<ServerNotification> {
        self.turn.as_ref()?;
        Some(self.status_event(self.status()))
    }

    fn status_event(&self, status: ThreadStatus) -> ServerNotification {
        ServerNotification::ThreadStatusChanged(ThreadStatusChangedNotification {
            thread_id: self.thread_id.clone(),
            status,
        })
    }
}

#[cfg(test)]
#[path = "translate_tests.rs"]
mod tests;
