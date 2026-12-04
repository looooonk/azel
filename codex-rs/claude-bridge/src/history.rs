//! Rebuilds the turns of a stored Claude Code session from its transcript, so a
//! resumed session shows the same history in Azel as in Claude Code.

use crate::items::AgentCall;
use crate::items::Progress;
use crate::items::ToolCall;
use crate::items::ToolOutcome;
use crate::items::agent_call_item;
use crate::items::tool_item;
use codex_app_server_protocol::CollabAgentStatus;
use codex_app_server_protocol::CollabAgentTool;
use codex_app_server_protocol::CollabAgentToolCallStatus;
use codex_app_server_protocol::SubAgentActivityKind;
use codex_app_server_protocol::ThreadItem;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::Turn;
use codex_app_server_protocol::TurnItemsView;
use codex_app_server_protocol::TurnStatus;
use codex_app_server_protocol::UserInput;
use codex_utils_absolute_path::AbsolutePathBuf;
use serde_json::Value;
use std::borrow::Cow;
use std::collections::HashMap;

/// Which transcript is being read.
pub(crate) enum Transcript<'a> {
    /// A session's own transcript, whose `Agent` calls start the subagents
    /// `agents` names.
    Session(&'a AgentThreads),
    /// A subagent's transcript, whose records are all sidechain records.
    Subagent,
}

/// The thread IDs of the subagents a session started.
pub(crate) struct AgentThreads {
    session_id: String,
    /// Subagents of the running process, by the ID of their `Agent` call.
    live: HashMap<String, String>,
}

/// A subagent found in a stored session.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct StoredAgent {
    pub(crate) thread_id: String,
    pub(crate) agent_id: String,
    pub(crate) kind: String,
    pub(crate) name: String,
}

/// A transcript's turns, and the subagents it started.
pub(crate) struct History {
    pub(crate) turns: Vec<Turn>,
    pub(crate) agents: Vec<StoredAgent>,
}

impl AgentThreads {
    pub(crate) fn new(session_id: &str, live: HashMap<String, String>) -> Self {
        Self {
            session_id: session_id.to_string(),
            live,
        }
    }

    fn thread_for(&self, call_id: &str, structured: Option<&Value>) -> Option<String> {
        self.live.get(call_id).cloned().or_else(|| {
            let agent_id = structured?.get("agentId")?.as_str()?;
            Some(stored_agent_thread_id(&self.session_id, agent_id))
        })
    }
}

/// A stable thread ID for a stored subagent, so its view opens the same way
/// every time. The session ID and agent ID are mixed into a version 8 UUID.
pub(crate) fn stored_agent_thread_id(session_id: &str, agent_id: &str) -> String {
    let session = uuid::Uuid::parse_str(session_id).map_or(0, |id| id.as_u128());
    let agent = agent_id.bytes().fold(0u128, |hash, byte| {
        hash.rotate_left(7) ^ u128::from(byte).wrapping_mul(0x9E37_79B9)
    });
    let mixed = session ^ agent.rotate_left(64) ^ agent;
    let versioned = (mixed & !(0xF << 76)) | (0x8 << 76);
    let varianted = (versioned & !(0x3 << 62)) | (0x2 << 62);
    uuid::Uuid::from_u128(varianted).to_string()
}

/// Converts transcript records into turns, oldest first.
///
/// Each prompt the user typed starts a turn. Metadata and tool results that
/// belong to earlier calls fold into the turn they extend.
pub(crate) fn turns_from_transcript(
    records: &[Value],
    cwd: &AbsolutePathBuf,
    transcript: Transcript<'_>,
) -> History {
    let mut builder = HistoryBuilder::default();
    let sidechain = matches!(transcript, Transcript::Subagent);
    if let Transcript::Session(agents) = transcript {
        builder.agents = Some(agents);
    }
    for record in records {
        if !sidechain && record.get("isSidechain").and_then(Value::as_bool) == Some(true) {
            continue;
        }
        let timestamp = record
            .get("timestamp")
            .and_then(Value::as_str)
            .and_then(|stamp| chrono::DateTime::parse_from_rfc3339(stamp).ok())
            .map(|stamp| stamp.timestamp_millis());
        match record.get("type").and_then(Value::as_str) {
            Some("user") => builder.user(record, timestamp, cwd),
            Some("assistant") => builder.assistant(record, timestamp, cwd),
            Some("system")
                if record.get("subtype").and_then(Value::as_str) == Some("compact_boundary") =>
            {
                let id = record_id(record);
                builder.push(ThreadItemPayload::ContextCompaction { id }, timestamp);
            }
            _ => {}
        }
    }
    builder.finish(cwd)
}

#[derive(Default)]
struct HistoryBuilder<'a> {
    turns: Vec<Turn>,
    current: Option<Turn>,
    /// Tool calls waiting for their results, by tool-use ID.
    pending: HashMap<String, (ToolCall, usize, usize)>,
    agents: Option<&'a AgentThreads>,
    found: Vec<StoredAgent>,
    /// Subagents started so far, for their agent-path names.
    spawned: usize,
}

impl HistoryBuilder<'_> {
    fn user(&mut self, record: &Value, timestamp: Option<i64>, cwd: &AbsolutePathBuf) {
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
                self.tool_result(block, record.get("toolUseResult"), cwd);
            }
            return;
        }
        if record.get("isMeta").and_then(Value::as_bool) == Some(true) {
            return;
        }
        let Some(text) = prompt_text(content) else {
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

    fn assistant(&mut self, record: &Value, timestamp: Option<i64>, cwd: &AbsolutePathBuf) {
        let Some(blocks) = record
            .get("message")
            .and_then(|message| message.get("content"))
            .and_then(Value::as_array)
        else {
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
                    let turn_index = self.ensure_turn(timestamp);
                    let item_index = self.current.as_ref().map_or(0, |turn| turn.items.len());
                    // The item is completed once its result arrives.
                    let item = self.call_item(&call, cwd, Progress::Running);
                    self.push(item, timestamp);
                    self.pending
                        .insert(call.id.clone(), (call, turn_index, item_index));
                }
                _ => {}
            }
        }
    }

    fn tool_result(&mut self, block: &Value, structured: Option<&Value>, cwd: &AbsolutePathBuf) {
        let Some(id) = block.get("tool_use_id").and_then(Value::as_str) else {
            return;
        };
        let Some((call, turn_index, item_index)) = self.pending.remove(id) else {
            return;
        };
        let null = Value::Null;
        let outcome = ToolOutcome {
            content: block.get("content").unwrap_or(&null),
            is_error: block.get("is_error").and_then(Value::as_bool) == Some(true),
            structured,
        };
        let payload = self.call_item(&call, cwd, Progress::Finished(outcome));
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
        if let Some(item) = self.item_mut(turn_index, item_index) {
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
    /// session's transcript, otherwise the tool's own item.
    fn call_item(
        &mut self,
        call: &ToolCall,
        cwd: &AbsolutePathBuf,
        progress: Progress<'_>,
    ) -> ThreadItemPayload {
        let Some(agents) = self
            .agents
            .filter(|_| crate::translate::is_agent_tool(&call.name))
        else {
            return tool_item(call, cwd, progress);
        };
        let structured = match progress {
            Progress::Finished(outcome) => outcome.structured,
            Progress::Running => None,
        };
        let receiver = agents.thread_for(&call.id, structured).unwrap_or_default();
        let (status, agent_status, message) = match progress {
            Progress::Running => (
                CollabAgentToolCallStatus::InProgress,
                CollabAgentStatus::Running,
                None,
            ),
            Progress::Finished(outcome) if outcome.is_error => (
                CollabAgentToolCallStatus::Failed,
                CollabAgentStatus::Errored,
                Some(crate::items::result_text(outcome.content)),
            ),
            Progress::Finished(outcome) => (
                CollabAgentToolCallStatus::Completed,
                CollabAgentStatus::Completed,
                Some(crate::items::result_text(outcome.content)),
            ),
        };
        if let Some(agent_id) = structured
            .and_then(|result| result.get("agentId"))
            .and_then(Value::as_str)
            && !receiver.is_empty()
        {
            let field = |key: &str| {
                call.input
                    .get(key)
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .to_string()
            };
            self.found.push(StoredAgent {
                thread_id: receiver.clone(),
                agent_id: agent_id.to_string(),
                kind: Some(field("subagent_type"))
                    .filter(|kind| !kind.is_empty())
                    .unwrap_or_else(|| "agent".to_string()),
                name: field("description"),
            });
        }
        let model = structured
            .and_then(|result| result.get("resolvedModel"))
            .or_else(|| call.input.get("model"))
            .and_then(Value::as_str)
            .map(str::to_string);
        agent_call_item(
            call,
            AgentCall {
                tool: CollabAgentTool::SpawnAgent,
                sender: &agents.session_id,
                receiver: &receiver,
                status,
                agent_status,
                message,
                model,
            },
        )
    }

    fn item_mut(&mut self, turn_index: usize, item_index: usize) -> Option<&mut ThreadItem> {
        let turn = if turn_index == self.turns.len() {
            self.current.as_mut()?
        } else {
            self.turns.get_mut(turn_index)?
        };
        turn.items.get_mut(item_index)
    }

    fn start_turn(&mut self, id: String, timestamp: Option<i64>) {
        if let Some(turn) = self.current.take() {
            self.turns.push(turn);
        }
        self.current = Some(Turn {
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

    /// Returns the index the current turn will have once finished.
    fn ensure_turn(&mut self, timestamp: Option<i64>) -> usize {
        if self.current.is_none() {
            self.start_turn(format!("turn-{}", self.turns.len()), timestamp);
        }
        self.turns.len()
    }

    fn push(&mut self, payload: ThreadItemPayload, timestamp: Option<i64>) {
        self.ensure_turn(timestamp);
        if let Some(turn) = self.current.as_mut() {
            if let Some(millis) = timestamp {
                turn.completed_at = Some(millis / 1000);
                turn.duration_ms = turn.started_at.map(|start| (millis - start * 1000).max(0));
            }
            turn.items.push(ThreadItem {
                payload,
                started_at_ms: timestamp,
                completed_at_ms: timestamp,
            });
        }
    }

    fn finish(mut self, cwd: &AbsolutePathBuf) -> History {
        // Calls that never got a result were interrupted.
        let interrupted = Value::String("Interrupted".to_string());
        let unresolved: Vec<_> = self.pending.drain().collect();
        for (_, (call, turn_index, item_index)) in unresolved {
            let outcome = ToolOutcome {
                content: &interrupted,
                is_error: true,
                structured: None,
            };
            let payload = self.call_item(&call, cwd, Progress::Finished(outcome));
            if let Some(item) = self.item_mut(turn_index, item_index) {
                item.payload = payload;
            }
        }
        if let Some(turn) = self.current.take() {
            self.turns.push(turn);
        }
        History {
            turns: self.turns,
            agents: self.found,
        }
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

/// The text the user typed, with `/command args` for a slash command.
///
/// Each text block is judged on its own, because a typed prompt can follow
/// blocks Claude Code generated, such as the file an IDE has open.
pub(crate) fn prompt_text(content: &Value) -> Option<String> {
    let typed: Vec<Cow<'_, str>> = match content {
        Value::String(text) => typed_part(text).into_iter().collect(),
        Value::Array(blocks) => blocks
            .iter()
            .filter(|block| block.get("type").and_then(Value::as_str) == Some("text"))
            .filter_map(|block| block.get("text").and_then(Value::as_str))
            .filter_map(typed_part)
            .collect(),
        _ => return None,
    };
    (!typed.is_empty()).then(|| typed.join("\n"))
}

/// One piece of user-role text as the user typed it. Local command output,
/// caveats, IDE context, and reminders are not prompts, but markup the user
/// typed or pasted is.
fn typed_part(text: &str) -> Option<Cow<'_, str>> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return None;
    }
    if !azel_claude_code::is_generated_prompt(trimmed) {
        return Some(Cow::Borrowed(text));
    }
    let name = tag_value(trimmed, "command-name")?;
    let args = tag_value(trimmed, "command-args").unwrap_or_default();
    Some(Cow::Owned(format!("{name} {args}").trim().to_string()))
}

fn tag_value(text: &str, tag: &str) -> Option<String> {
    let open = format!("<{tag}>");
    let close = format!("</{tag}>");
    let start = text.find(&open)? + open.len();
    let end = text[start..].find(&close)? + start;
    Some(text[start..end].trim().to_string())
}

#[cfg(test)]
#[path = "history_tests.rs"]
mod tests;
