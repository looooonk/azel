//! Rebuilds the turns of a stored Claude Code session from its transcript, so a
//! resumed session shows the same history in Azel as in Claude Code.

use crate::items::Progress;
use crate::items::ToolCall;
use crate::items::ToolOutcome;
use crate::items::tool_item;
use codex_app_server_protocol::ThreadItem;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::Turn;
use codex_app_server_protocol::TurnItemsView;
use codex_app_server_protocol::TurnStatus;
use codex_app_server_protocol::UserInput;
use codex_utils_absolute_path::AbsolutePathBuf;
use serde_json::Value;
use std::collections::HashMap;

/// Converts transcript records into turns, oldest first.
///
/// Each prompt the user typed starts a turn. Subagent records, metadata, and
/// tool results that belong to earlier calls fold into the turn they extend.
pub(crate) fn turns_from_transcript(records: &[Value], cwd: &AbsolutePathBuf) -> Vec<Turn> {
    let mut builder = HistoryBuilder::default();
    for record in records {
        if record.get("isSidechain").and_then(Value::as_bool) == Some(true) {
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
struct HistoryBuilder {
    turns: Vec<Turn>,
    current: Option<Turn>,
    /// Tool calls waiting for their results, by tool-use ID.
    pending: HashMap<String, (ToolCall, usize, usize)>,
}

impl HistoryBuilder {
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
                    self.push(tool_item(&call, cwd, Progress::Running), timestamp);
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
        let payload = tool_item(&call, cwd, Progress::Finished(outcome));
        if let Some(item) = self.item_mut(turn_index, item_index) {
            item.payload = payload;
        }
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

    fn finish(mut self, cwd: &AbsolutePathBuf) -> Vec<Turn> {
        // Calls that never got a result were interrupted.
        let interrupted = Value::String("Interrupted".to_string());
        let unresolved: Vec<_> = self.pending.drain().collect();
        for (_, (call, turn_index, item_index)) in unresolved {
            let outcome = ToolOutcome {
                content: &interrupted,
                is_error: true,
                structured: None,
            };
            let payload = tool_item(&call, cwd, Progress::Finished(outcome));
            if let Some(item) = self.item_mut(turn_index, item_index) {
                item.payload = payload;
            }
        }
        if let Some(turn) = self.current.take() {
            self.turns.push(turn);
        }
        self.turns
    }
}

pub(crate) fn agent_message(id: String, text: String) -> ThreadItemPayload {
    ThreadItemPayload::AgentMessage {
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

/// The text the user typed, or `/command args` for a slash command.
pub(crate) fn prompt_text(content: &Value) -> Option<String> {
    let text = match content {
        Value::String(text) => text.clone(),
        Value::Array(blocks) => blocks
            .iter()
            .filter(|block| block.get("type").and_then(Value::as_str) == Some("text"))
            .filter_map(|block| block.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join("\n"),
        _ => return None,
    };
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Some(name) = tag_value(trimmed, "command-name") {
        let args = tag_value(trimmed, "command-args").unwrap_or_default();
        return Some(format!("{name} {args}").trim().to_string());
    }
    if trimmed.starts_with('<') {
        // Local command output, caveats, and reminders are not prompts.
        return None;
    }
    Some(text)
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
