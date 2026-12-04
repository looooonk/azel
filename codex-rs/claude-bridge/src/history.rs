//! Rebuilds the turns of a stored Claude Code session from its transcript, so a
//! resumed session shows the same history in Azel as in Claude Code.
//!
//! A transcript holds every branch the conversation ever took. [`chain`]
//! decides which records the user ended up with, and only those become turns.
//!
//! A turn keeps the outcome Claude Code recorded for it. The marker written
//! when the user stops a turn makes it interrupted, as does a tool call that
//! never got a result, and a reply that reports an API error makes it failed.

use crate::items::Progress;
use crate::items::ToolCall;
use crate::items::ToolOutcome;
use crate::items::tool_item;
use codex_app_server_protocol::CollabAgentToolCallStatus;
use codex_app_server_protocol::SubAgentActivityKind;
use codex_app_server_protocol::ThreadItem;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::Turn;
use codex_app_server_protocol::TurnError;
use codex_app_server_protocol::TurnItemsView;
use codex_app_server_protocol::TurnStatus;
use codex_app_server_protocol::UserInput;
use codex_utils_absolute_path::AbsolutePathBuf;
use serde_json::Value;
use std::collections::HashMap;

mod agents;
mod chain;
mod prompt;
mod reader;

pub(crate) use agents::AgentThreads;
pub(crate) use agents::StoredAgent;
pub(crate) use reader::HistoryReader;

/// Which transcript is being read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Transcript {
    /// A session's own transcript, whose `Agent` calls start the subagents
    /// the threads name.
    Session(AgentThreads),
    /// A subagent's transcript, whose records are all sidechain records.
    Subagent,
}

/// Whether the session is still writing the transcript's last turn.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Tail<'a> {
    /// Nothing is running: a tool call without a result was cut short.
    Settled,
    /// The session is running the turn with this ID, so the last turn's
    /// unanswered tool calls are still running too.
    Running(&'a str),
}

/// A transcript's turns, and the subagents it started.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct History {
    pub(crate) turns: Vec<Turn>,
    pub(crate) agents: Vec<StoredAgent>,
    pub(crate) model: Option<String>,
    /// For each turn, the UUID of the last reply before its prompt, which is
    /// where a copy of the session that leaves the turn out ends.
    pub(crate) replies_before: Vec<Option<String>>,
}

/// The records turns are built from.
#[derive(Debug, Clone, Copy)]
enum Content {
    User,
    Assistant,
    Compaction,
}

impl Content {
    fn of(record: &Value) -> Option<Self> {
        let field = |key: &str| record.get(key).and_then(Value::as_str);
        match field("type")? {
            "user" => Some(Self::User),
            "assistant" => Some(Self::Assistant),
            "system" if field("subtype") == Some("compact_boundary") => Some(Self::Compaction),
            _ => None,
        }
    }
}

#[derive(Debug, Clone)]
struct HistoryBuilder {
    cwd: AbsolutePathBuf,
    /// The session's subagent threads. A subagent's own transcript has none.
    agents: Option<AgentThreads>,
    /// The turns so far. Records extend the last one.
    turns: Vec<Turn>,
    /// Tool calls waiting for their results, by tool-use ID.
    pending: HashMap<String, PendingCall>,
    found: Vec<StoredAgent>,
    /// Subagents started so far, for their agent-path names.
    spawned: usize,
    /// The last real assistant model on the selected branch.
    model: Option<String>,
    /// The UUID of the last reply read.
    last_reply: Option<String>,
    /// The reply that was the last one when each turn started.
    replies_before: Vec<Option<String>>,
}

/// A tool call without a result yet, and where its item is.
#[derive(Debug, Clone)]
struct PendingCall {
    call: ToolCall,
    turn: usize,
    item: usize,
}

impl HistoryBuilder {
    fn new(cwd: AbsolutePathBuf, agents: Option<AgentThreads>) -> Self {
        Self {
            cwd,
            agents,
            turns: Vec::new(),
            pending: HashMap::new(),
            found: Vec::new(),
            spawned: 0,
            model: None,
            last_reply: None,
            replies_before: Vec::new(),
        }
    }

    /// Adds a record to the turns. Returns whether it is part of them.
    fn record(&mut self, content: Content, record: &Value) -> bool {
        // A session's sidechain records belong to its subagents' transcripts.
        if self.agents.is_some() && record.get("isSidechain").and_then(Value::as_bool) == Some(true)
        {
            return false;
        }
        let timestamp = record
            .get("timestamp")
            .and_then(Value::as_str)
            .and_then(|stamp| chrono::DateTime::parse_from_rfc3339(stamp).ok())
            .map(|stamp| stamp.timestamp_millis());
        match content {
            Content::User => self.user(record, timestamp),
            Content::Assistant => {
                self.assistant(record, timestamp);
                // Noted last: a reply that opens a turn does not come before it.
                if let Some(uuid) = record.get("uuid").and_then(Value::as_str) {
                    self.last_reply = Some(uuid.to_string());
                }
            }
            Content::Compaction => {
                let id = record_id(record);
                self.push(ThreadItemPayload::ContextCompaction { id }, timestamp);
            }
        }
        true
    }

    fn user(&mut self, record: &Value, timestamp: Option<i64>) {
        let Some(content) = record
            .get("message")
            .and_then(|message| message.get("content"))
        else {
            return;
        };
        if let Some(blocks) = content.as_array()
            && blocks
                .iter()
                .any(|block| block.get("type").and_then(Value::as_str) == Some("tool_result"))
        {
            for block in blocks {
                self.tool_result(block, record.get("toolUseResult"));
            }
            return;
        }
        if prompt::is_interruption(content) {
            self.end_turn(TurnStatus::Interrupted, /*error*/ None, timestamp);
        }
        // Claude Code stores the summary of a compacted conversation as a user
        // record of its own. The compaction item stands for it.
        let marked = |key: &str| record.get(key).and_then(Value::as_bool) == Some(true);
        if marked("isMeta") || marked("isCompactSummary") {
            return;
        }
        let Some(text) = prompt::prompt_text(content) else {
            return;
        };
        self.start_turn(record_id(record), timestamp);
        let input = UserInput::Text {
            text,
            text_elements: Vec::new(),
        };
        self.push(
            ThreadItemPayload::UserMessage {
                id: record_id(record),
                client_id: None,
                content: vec![input],
            },
            timestamp,
        );
    }

    fn assistant(&mut self, record: &Value, timestamp: Option<i64>) {
        if let Some(model) = record.pointer("/message/model").and_then(Value::as_str)
            && !model.is_empty()
            && !model.starts_with('<')
        {
            self.model = Some(model.to_string());
        }
        let Some(content) = record
            .get("message")
            .and_then(|message| message.get("content"))
        else {
            return;
        };
        // Claude Code records an API error as a reply of its own. It is how
        // the turn ended, not something the model said.
        if record.get("isApiErrorMessage").and_then(Value::as_bool) == Some(true) {
            let error = TurnError {
                message: prompt::text_blocks(content).collect::<Vec<_>>().join("\n"),
                codex_error_info: None,
                additional_details: None,
                misalignment: None,
            };
            self.end_turn(TurnStatus::Failed, Some(error), timestamp);
            return;
        }
        let Some(blocks) = content.as_array() else {
            return;
        };
        let message_id = record_id(record);
        for (index, block) in blocks.iter().enumerate() {
            let id = format!("{message_id}:{index}");
            match block.get("type").and_then(Value::as_str) {
                Some("text") => {
                    let text = block
                        .get("text")
                        .and_then(Value::as_str)
                        .unwrap_or_default();
                    if !text.trim().is_empty() {
                        self.push(agent_message(id, text.to_string()), timestamp);
                    }
                }
                Some("thinking") => {
                    let thinking = block
                        .get("thinking")
                        .and_then(Value::as_str)
                        .unwrap_or_default();
                    if !thinking.trim().is_empty() {
                        self.push(
                            ThreadItemPayload::Reasoning {
                                id,
                                summary: Vec::new(),
                                content: vec![thinking.to_string()],
                            },
                            timestamp,
                        );
                    }
                }
                Some("tool_use") => {
                    let call = ToolCall {
                        id: block
                            .get("id")
                            .and_then(Value::as_str)
                            .unwrap_or(&id)
                            .to_string(),
                        name: block
                            .get("name")
                            .and_then(Value::as_str)
                            .unwrap_or_default()
                            .to_string(),
                        input: block.get("input").cloned().unwrap_or(Value::Null),
                    };
                    // The item is completed once its result arrives.
                    let (item, _) = self.call_item(&call, Progress::Running);
                    let turn = self.ensure_turn(timestamp);
                    let pending = PendingCall {
                        turn,
                        item: self.turns[turn].items.len(),
                        call,
                    };
                    self.push(item, timestamp);
                    self.pending.insert(pending.call.id.clone(), pending);
                }
                _ => {}
            }
        }
    }

    fn tool_result(&mut self, block: &Value, structured: Option<&Value>) {
        let Some(id) = block.get("tool_use_id").and_then(Value::as_str) else {
            return;
        };
        let Some(PendingCall { call, turn, item }) = self.pending.remove(id) else {
            return;
        };
        let null = Value::Null;
        let outcome = ToolOutcome {
            content: block.get("content").unwrap_or(&null),
            is_error: block.get("is_error").and_then(Value::as_bool) == Some(true),
            structured,
        };
        let (payload, found) = self.call_item(&call, Progress::Finished(outcome));
        self.found.extend(found);
        let finished_agent = match &payload {
            ThreadItemPayload::CollabAgentToolCall {
                receiver_thread_ids,
                status,
                model,
                ..
            } if !receiver_thread_ids.is_empty() => Some((
                receiver_thread_ids[0].clone(),
                status.clone(),
                model.clone(),
            )),
            _ => None,
        };
        if let Some(item) = self
            .turns
            .get_mut(turn)
            .and_then(|turn| turn.items.get_mut(item))
        {
            item.payload = payload;
        }
        if let Some((agent_thread_id, status, model)) = finished_agent {
            self.spawned += 1;
            let kind = call
                .input
                .get("subagent_type")
                .and_then(Value::as_str)
                .unwrap_or("agent");
            let activity = ThreadItemPayload::SubAgentActivity {
                model,
                reasoning_effort: None,
                id: format!("{}:finished", call.id),
                kind: match status {
                    CollabAgentToolCallStatus::Completed => SubAgentActivityKind::Completed,
                    _ => SubAgentActivityKind::Interrupted,
                },
                agent_thread_id,
                agent_path: format!(
                    "/root/{}_{}",
                    crate::translate::agent_name(kind),
                    self.spawned
                ),
            };
            self.push(activity, /*timestamp*/ None);
        }
    }

    /// The item for a tool call: a subagent spawn for `Agent` calls in a
    /// session's transcript, otherwise the tool's own item. A finished
    /// `Agent` call also names the stored subagent it ran.
    fn call_item(
        &self,
        call: &ToolCall,
        progress: Progress<'_>,
    ) -> (ThreadItemPayload, Option<StoredAgent>) {
        match &self.agents {
            Some(agents) if crate::translate::is_agent_tool(&call.name) => {
                agents.call_item(call, progress)
            }
            _ => (tool_item(call, &self.cwd, progress), None),
        }
    }

    fn start_turn(&mut self, id: String, timestamp: Option<i64>) {
        self.replies_before.push(self.last_reply.clone());
        self.turns.push(Turn {
            id,
            root_turn_id: None,
            items: Vec::new(),
            items_view: TurnItemsView::Full,
            status: TurnStatus::Completed,
            error: None,
            started_at: timestamp.map(|millis| millis / 1000),
            completed_at: timestamp.map(|millis| millis / 1000),
            duration_ms: None,
        });
    }

    /// The index of the turn records extend, which is started when a
    /// transcript opens without a prompt.
    fn ensure_turn(&mut self, timestamp: Option<i64>) -> usize {
        if self.turns.is_empty() {
            self.start_turn("turn-0".to_string(), timestamp);
        }
        self.turns.len() - 1
    }

    fn push(&mut self, payload: ThreadItemPayload, timestamp: Option<i64>) {
        let turn = self.ensure_turn(timestamp);
        let turn = &mut self.turns[turn];
        extend_to(turn, timestamp);
        turn.items.push(ThreadItem {
            payload,
            started_at_ms: timestamp,
            completed_at_ms: timestamp,
        });
    }

    /// Records how the current turn ended. The first outcome stands: what
    /// Claude Code still wrote for a turn after stopping it does not undo it.
    fn end_turn(&mut self, status: TurnStatus, error: Option<TurnError>, timestamp: Option<i64>) {
        let turn = self.ensure_turn(timestamp);
        let turn = &mut self.turns[turn];
        extend_to(turn, timestamp);
        if turn.status == TurnStatus::Completed {
            turn.status = status;
            turn.error = error;
        }
    }

    fn history(&self, tail: Tail<'_>) -> History {
        let mut turns = self.turns.clone();
        let last = turns.len().checked_sub(1);
        let running = match tail {
            Tail::Running(turn_id) => last.map(|last| (last, turn_id)),
            Tail::Settled => None,
        };
        // Calls that never got a result were interrupted, and so was their turn.
        let interrupted = Value::String("Interrupted".to_string());
        for PendingCall { call, turn, item } in self.pending.values() {
            let Some(turn) = turns
                .get_mut(*turn)
                .filter(|_| running.is_none_or(|(last, _)| last != *turn))
            else {
                continue;
            };
            let outcome = ToolOutcome {
                content: &interrupted,
                is_error: true,
                structured: None,
            };
            let (payload, _) = self.call_item(call, Progress::Finished(outcome));
            if let Some(item) = turn.items.get_mut(*item) {
                item.payload = payload;
            }
            if turn.status == TurnStatus::Completed {
                turn.status = TurnStatus::Interrupted;
            }
        }
        if let Some((last, turn_id)) = running
            && let Some(turn) = turns
                .get_mut(last)
                .filter(|turn| turn.id == turn_id && turn.status == TurnStatus::Completed)
        {
            turn.status = TurnStatus::InProgress;
            turn.completed_at = None;
            turn.duration_ms = None;
        }
        History {
            turns,
            model: self.model.clone(),
            agents: self.found.clone(),
            replies_before: self.replies_before.clone(),
        }
    }
}

/// Moves a turn's end to a record written at `timestamp`.
fn extend_to(turn: &mut Turn, timestamp: Option<i64>) {
    if let Some(millis) = timestamp {
        turn.completed_at = Some(millis / 1000);
        turn.duration_ms = turn.started_at.map(|start| (millis - start * 1000).max(0));
    }
}

pub(crate) fn agent_message(id: String, text: String) -> ThreadItemPayload {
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

fn record_id(record: &Value) -> String {
    record
        .get("uuid")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string()
}

#[cfg(test)]
#[path = "history_tests.rs"]
mod tests;
