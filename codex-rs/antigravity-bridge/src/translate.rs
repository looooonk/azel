//! Translates an Antigravity session's ACP updates into the app-server
//! notifications both Azel interfaces already render: turn and item
//! lifecycles, streamed text, tool cards, plans, titles, and token usage.
//!
//! The same translation rebuilds a session's history from the updates
//! `session/load` replays, with its notifications discarded.

use crate::items::Outcome;
use crate::items::changes_files;
use crate::items::chunk_text;
use crate::items::has_diff;
use crate::items::merge_call;
use crate::items::tool_item;
use azel_antigravity::protocol::ContentBlock;
use azel_antigravity::protocol::PlanEntry;
use azel_antigravity::protocol::SessionUpdate;
use azel_antigravity::protocol::ToolCall;
use codex_app_server_protocol::AgentMessageDeltaNotification;
use codex_app_server_protocol::ItemCompletedNotification;
use codex_app_server_protocol::ItemStartedNotification;
use codex_app_server_protocol::ReasoningTextDeltaNotification;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ThreadActiveFlag;
use codex_app_server_protocol::ThreadItem;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::ThreadNameUpdatedNotification;
use codex_app_server_protocol::ThreadStatus;
use codex_app_server_protocol::ThreadStatusChangedNotification;
use codex_app_server_protocol::TokenUsageBreakdown;
use codex_app_server_protocol::Turn;
use codex_app_server_protocol::TurnModelActivity;
use codex_app_server_protocol::TurnModelActivityNotification;
use codex_app_server_protocol::TurnPlanStep;
use codex_app_server_protocol::TurnPlanStepStatus;
use codex_app_server_protocol::TurnPlanUpdatedNotification;
use codex_app_server_protocol::UserInput;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::collections::BTreeSet;
use std::collections::HashMap;
use std::collections::HashSet;
use std::collections::VecDeque;

mod queue;
mod turns;

pub(crate) use queue::PendingTurn;
pub(crate) use turns::Send;
pub(crate) use turns::now_ms;

/// Per-session translation state.
pub(crate) struct Translator {
    thread_id: String,
    cwd: AbsolutePathBuf,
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
    held: Option<queue::Held>,
}

struct OpenText {
    item_id: String,
    thought: bool,
    text: String,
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

    /// The turn Antigravity is running, which excludes one still being sent.
    pub(crate) fn running_turn_id(&self) -> Option<&str> {
        self.turn
            .as_ref()
            .filter(|turn| turn.held.is_none())
            .map(|turn| turn.id.as_str())
    }

    /// The session's turns, the running one last.
    pub(crate) fn turns(&self) -> Vec<Turn> {
        let mut turns = self.history.clone();
        if let Some(turn) = self.turn.as_ref().filter(|turn| turn.held.is_none()) {
            let mut record = turn.record(codex_app_server_protocol::TurnStatus::InProgress);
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
        self.turn
            .as_ref()
            .filter(|turn| turn.held.is_none())
            .map(|turn| turn.record(codex_app_server_protocol::TurnStatus::InProgress))
    }

    /// The thread's status as the session list shows it.
    pub(crate) fn status(&self) -> ThreadStatus {
        match &self.turn {
            Some(turn) if turn.held.is_none() => ThreadStatus::Active {
                active_flags: (!turn.waiting.is_empty())
                    .then_some(ThreadActiveFlag::WaitingOnApproval)
                    .into_iter()
                    .collect(),
            },
            Some(_) | None => ThreadStatus::Idle,
        }
    }

    /// Translates one session update.
    pub(crate) fn update(&mut self, update: &SessionUpdate) -> Vec<ServerNotification> {
        let events = match update {
            SessionUpdate::UserMessageChunk { content } => self.user_chunk(content),
            SessionUpdate::AgentMessageChunk {
                content,
                message_id,
            }
            | SessionUpdate::AgentThoughtChunk {
                content,
                message_id,
            } => {
                let thought = matches!(update, SessionUpdate::AgentThoughtChunk { .. });
                let events = self.text_chunk(thought, &chunk_text(content));
                if let (Some(turn), Some(step)) = (&self.turn, message_id)
                    && self.fork_points.get(&turn.id) != Some(step)
                {
                    self.fork_points.insert(turn.id.clone(), step.clone());
                }
                events
            }
            SessionUpdate::ToolCall(call) | SessionUpdate::ToolCallUpdate(call) => {
                self.tool_update(call.clone())
            }
            SessionUpdate::Plan { entries } => self.plan(entries),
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

    fn user_chunk(&mut self, content: &ContentBlock) -> Vec<ServerNotification> {
        // Live turns report the user's message themselves; only a replay
        // tells where one turn ends and the next begins.
        if !self.replaying {
            return Vec::new();
        }
        let text = chunk_text(content);
        let continues = self.turn.as_ref().is_some_and(|turn| {
            turn.open.is_none() && turn.items.len() == 1 && turn.tools.is_empty()
        });
        if !continues {
            self.end_replayed_turn();
            let id = self.next_turn_id();
            self.turn = Some(ActiveTurn::new(id, turns::now_ms()));
        }
        let Some(turn) = self.turn.as_mut() else {
            return Vec::new();
        };
        match turn.items.first_mut().map(|item| &mut item.payload) {
            Some(ThreadItemPayload::UserMessage { content, .. }) => {
                if let Some(UserInput::Text { text: existing, .. }) = content.last_mut() {
                    existing.push_str(&text);
                }
            }
            _ => {
                let item = ThreadItemPayload::UserMessage {
                    id: format!("{}:user", turn.id),
                    client_id: None,
                    content: vec![UserInput::Text {
                        text,
                        text_elements: Vec::new(),
                    }],
                };
                turn.items.push(finished(item));
            }
        }
        Vec::new()
    }

    fn text_chunk(&mut self, thought: bool, delta: &str) -> Vec<ServerNotification> {
        let mut events = self.ensure_replay_turn();
        if !delta.is_empty()
            && let Some(turn) = &mut self.turn
            && !turn.foreground_tools.is_empty()
        {
            turn.foreground_tools.clear();
            events.extend(self.activity(TurnModelActivity::Generating));
        }
        let same_kind = self
            .turn
            .as_ref()
            .and_then(|turn| turn.open.as_ref())
            .is_some_and(|open| open.thought == thought);
        if !same_kind {
            events.extend(self.close_text());
            let Some(turn) = self.turn.as_mut() else {
                return events;
            };
            let item_id = format!("{}:i{}", turn.id, turn.items.len());
            turn.open = Some(OpenText {
                item_id: item_id.clone(),
                thought,
                text: String::new(),
            });
            let item = text_item(item_id, thought, String::new());
            turn.items.push(started(item.clone()));
            events.extend(self.item_started(item));
        }
        let thread_id = self.thread_id.clone();
        let Some(turn) = self.turn.as_mut() else {
            return events;
        };
        let Some(open) = turn.open.as_mut() else {
            return events;
        };
        open.text.push_str(delta);
        let (turn_id, item_id, delta) = (turn.id.clone(), open.item_id.clone(), delta.to_string());
        events.push(if thought {
            ServerNotification::ReasoningTextDelta(ReasoningTextDeltaNotification {
                thread_id,
                turn_id,
                item_id,
                delta,
                content_index: 0,
            })
        } else {
            ServerNotification::AgentMessageDelta(AgentMessageDeltaNotification {
                thread_id,
                turn_id,
                item_id,
                delta,
            })
        });
        events
    }

    /// Completes the message or thought being streamed.
    fn close_text(&mut self) -> Vec<ServerNotification> {
        let Some(open) = self.turn.as_mut().and_then(|turn| turn.open.take()) else {
            return Vec::new();
        };
        let item = text_item(open.item_id, open.thought, open.text);
        self.item_completed(item)
    }

    fn tool_update(&mut self, update: ToolCall) -> Vec<ServerNotification> {
        let mut events = self.ensure_replay_turn();
        events.extend(self.close_text());
        let cwd = self.cwd.clone();
        let Some(turn) = self.turn.as_mut() else {
            return events;
        };
        let id = update.tool_call_id.clone();
        let new_call = !turn.tools.contains_key(&id);
        let (call, shown) = turn
            .tools
            .entry(id.clone())
            .and_modify(|(call, _)| merge_call(call, update.clone()))
            .or_insert_with(|| (update, false));
        let outcome = Outcome::of(call, turn.declined.contains(&id));
        let was_generating = turn.foreground_tools.is_empty();
        if outcome == Outcome::Running && new_call {
            turn.foreground_tools.insert(id.clone());
        } else if outcome != Outcome::Running {
            turn.foreground_tools.remove(&id);
        }
        let generating = turn.foreground_tools.is_empty();
        // A file change's card waits for its diff, unless it never gets one.
        let ready = !changes_files(call) || has_diff(call) || outcome != Outcome::Running;
        let item = tool_item(call, &cwd, outcome);
        let start = ready && !*shown;
        *shown |= ready;
        if start {
            turn.items.push(started(item.clone()));
        } else if let Some(existing) = turn.items.iter_mut().find(|existing| existing.id() == id) {
            existing.payload = item.clone();
        }
        if was_generating != generating {
            events.extend(self.activity(if generating {
                TurnModelActivity::Generating
            } else {
                TurnModelActivity::WaitingForTool
            }));
        }
        if start {
            events.extend(self.item_started(item.clone()));
        }
        if outcome != Outcome::Running {
            events.extend(self.item_completed(item));
        }
        events
    }

    fn plan(&mut self, entries: &[PlanEntry]) -> Vec<ServerNotification> {
        let mut events = self.ensure_replay_turn();
        let plan = entries
            .iter()
            .map(|entry| TurnPlanStep {
                step: entry.content.clone(),
                status: match entry.status.as_str() {
                    "completed" => TurnPlanStepStatus::Completed,
                    "in_progress" => TurnPlanStepStatus::InProgress,
                    _ => TurnPlanStepStatus::Pending,
                },
            })
            .collect();
        if let Some(turn) = &self.turn {
            events.push(ServerNotification::TurnPlanUpdated(
                TurnPlanUpdatedNotification {
                    thread_id: self.thread_id.clone(),
                    turn_id: turn.id.clone(),
                    explanation: None,
                    plan,
                },
            ));
        }
        events
    }

    /// Replayed output before any user message, such as from a conversation
    /// that began elsewhere, still needs a turn to belong to.
    fn ensure_replay_turn(&mut self) -> Vec<ServerNotification> {
        if self.replaying && self.turn.is_none() {
            let id = self.next_turn_id();
            self.turn = Some(ActiveTurn::new(id, turns::now_ms()));
        }
        Vec::new()
    }

    fn activity(&self, activity: TurnModelActivity) -> Option<ServerNotification> {
        Some(ServerNotification::TurnModelActivity(
            TurnModelActivityNotification {
                thread_id: self.thread_id.clone(),
                turn_id: self.turn.as_ref()?.id.clone(),
                activity,
            },
        ))
    }

    fn next_turn_id(&self) -> String {
        format!("{}:t{}", self.thread_id, self.history.len())
    }

    fn item_started(&self, payload: ThreadItemPayload) -> Vec<ServerNotification> {
        let Some(turn) = &self.turn else {
            return Vec::new();
        };
        let now = turns::now_ms();
        vec![ServerNotification::ItemStarted(ItemStartedNotification {
            item: ThreadItem {
                payload,
                started_at_ms: Some(now),
                completed_at_ms: None,
            },
            thread_id: self.thread_id.clone(),
            turn_id: turn.id.clone(),
            started_at_ms: now,
        })]
    }

    /// Reports an item as completed and records its final form.
    fn item_completed(&mut self, payload: ThreadItemPayload) -> Vec<ServerNotification> {
        let now = turns::now_ms();
        let Some(turn) = self.turn.as_mut() else {
            return Vec::new();
        };
        if let Some(existing) = turn
            .items
            .iter_mut()
            .find(|existing| existing.id() == payload.id())
        {
            existing.payload = payload.clone();
            existing.completed_at_ms = Some(now);
        }
        vec![ServerNotification::ItemCompleted(
            ItemCompletedNotification {
                content_token_count: None,
                item: ThreadItem {
                    payload,
                    started_at_ms: None,
                    completed_at_ms: Some(now),
                },
                thread_id: self.thread_id.clone(),
                turn_id: turn.id.clone(),
                completed_at_ms: now,
            },
        )]
    }

    fn status_changed(&self) -> Option<ServerNotification> {
        self.turn.as_ref()?;
        Some(ServerNotification::ThreadStatusChanged(
            ThreadStatusChangedNotification {
                thread_id: self.thread_id.clone(),
                status: self.status(),
            },
        ))
    }
}

fn text_item(id: String, thought: bool, text: String) -> ThreadItemPayload {
    if thought {
        ThreadItemPayload::Reasoning {
            id,
            summary: Vec::new(),
            content: if text.is_empty() {
                Vec::new()
            } else {
                vec![text]
            },
        }
    } else {
        ThreadItemPayload::AgentMessage {
            moderation: None,
            id,
            text,
            phase: None,
            memory_citation: None,
            delivery: None,
            questions: None,
        }
    }
}

fn started(payload: ThreadItemPayload) -> ThreadItem {
    ThreadItem {
        payload,
        started_at_ms: Some(turns::now_ms()),
        completed_at_ms: None,
    }
}

fn finished(payload: ThreadItemPayload) -> ThreadItem {
    let now = turns::now_ms();
    ThreadItem {
        payload,
        started_at_ms: Some(now),
        completed_at_ms: Some(now),
    }
}

#[cfg(test)]
#[path = "translate_tests.rs"]
mod tests;
