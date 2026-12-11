//! Streamed model output, complete responses, and tool results.

use super::StreamBlock;
use super::Translator;
use super::breakdown;
use super::subagents::is_agent_tool;
use crate::history::agent_message;
use crate::items::Progress;
use crate::items::ToolCall;
use crate::items::ToolOutcome;
use crate::items::result_text;
use crate::items::tool_item;
use azel_claude_code::protocol::ContentBlock;
use azel_claude_code::protocol::ContentDelta;
use azel_claude_code::protocol::StreamEventPayload;
use azel_claude_code::protocol::Usage;
use codex_app_server_protocol::AgentMessageDeltaNotification;
use codex_app_server_protocol::ReasoningTextDeltaNotification;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::TurnModelActivity;
use codex_app_server_protocol::TurnPlanStep;
use codex_app_server_protocol::TurnPlanStepStatus;
use codex_app_server_protocol::TurnPlanUpdatedNotification;
use serde_json::Value;

impl Translator {
    pub(super) fn stream_event(&mut self, event: &StreamEventPayload) -> Vec<ServerNotification> {
        let mut events = self.ensure_turn();
        let Some(turn) = self.turn.as_mut() else {
            return events;
        };
        match event {
            StreamEventPayload::MessageStart { message } => {
                self.model = Some(message.model.clone());
                turn.message_id = message.id.clone();
                turn.blocks.clear();
                turn.streamed_messages.push(message.id.clone());
                events.push(self.activity(TurnModelActivity::Generating));
            }
            StreamEventPayload::ContentBlockStart {
                index,
                content_block,
            } => {
                let item_id = format!("{}:{index}", turn.message_id);
                let block = match content_block {
                    ContentBlock::Text { .. } => StreamBlock::Text {
                        item_id,
                        text: String::new(),
                    },
                    ContentBlock::Thinking { .. } => StreamBlock::Thinking {
                        item_id,
                        text: String::new(),
                    },
                    ContentBlock::ToolUse { id, name, .. } => StreamBlock::Tool {
                        call: ToolCall {
                            id: id.clone(),
                            name: name.clone(),
                            input: Value::Null,
                        },
                        json: String::new(),
                    },
                    _ => StreamBlock::Other,
                };
                let started = match &block {
                    StreamBlock::Text { item_id, .. } => {
                        Some(agent_message(item_id.clone(), String::new()))
                    }
                    StreamBlock::Thinking { item_id, .. } => Some(ThreadItemPayload::Reasoning {
                        id: item_id.clone(),
                        summary: Vec::new(),
                        content: Vec::new(),
                    }),
                    StreamBlock::Tool { .. } | StreamBlock::Other => None,
                };
                turn.blocks.insert(*index, block);
                if let Some(item) = started {
                    events.extend(self.item_started(item));
                }
            }
            StreamEventPayload::ContentBlockDelta { index, delta } => {
                events.extend(self.block_delta(*index, delta));
            }
            StreamEventPayload::ContentBlockStop { index } => {
                events.extend(self.block_stop(*index));
            }
            StreamEventPayload::MessageDelta { delta, usage } => {
                // Interim usage is cumulative and doesn't mark the end of generation.
                if delta.stop_reason.is_none() {
                    return events;
                }
                events.push(self.activity(TurnModelActivity::Usage {
                    output_tokens: i64::try_from(usage.output_tokens).unwrap_or(i64::MAX),
                }));
                if delta.stop_reason.as_deref() == Some("tool_use") {
                    events.push(self.activity(TurnModelActivity::WaitingForTool));
                }
            }
            StreamEventPayload::MessageStop | StreamEventPayload::Other => {}
        }
        events
    }

    fn block_delta(&mut self, index: u32, delta: &ContentDelta) -> Vec<ServerNotification> {
        let thread_id = self.thread_id.clone();
        let Some(turn) = self.turn.as_mut() else {
            return Vec::new();
        };
        let turn_id = turn.id.clone();
        match (turn.blocks.get_mut(&index), delta) {
            (Some(StreamBlock::Text { item_id, text }), ContentDelta::Text(delta)) => {
                text.push_str(delta);
                vec![ServerNotification::AgentMessageDelta(
                    AgentMessageDeltaNotification {
                        thread_id,
                        turn_id,
                        item_id: item_id.clone(),
                        delta: delta.clone(),
                    },
                )]
            }
            (Some(StreamBlock::Thinking { item_id, text }), ContentDelta::Thinking(delta)) => {
                text.push_str(delta);
                vec![ServerNotification::ReasoningTextDelta(
                    ReasoningTextDeltaNotification {
                        thread_id,
                        turn_id,
                        item_id: item_id.clone(),
                        delta: delta.clone(),
                        content_index: 0,
                    },
                )]
            }
            (Some(StreamBlock::Tool { json, .. }), ContentDelta::InputJson(fragment)) => {
                let mut previous = json.chars().next_back().unwrap_or_default();
                let estimated_tokens =
                    codex_protocol::output_tokens::estimate_tokens(fragment, &mut previous);
                json.push_str(fragment);
                vec![self.activity(TurnModelActivity::ToolInput { estimated_tokens })]
            }
            _ => Vec::new(),
        }
    }

    fn block_stop(&mut self, index: u32) -> Vec<ServerNotification> {
        let Some(turn) = self.turn.as_mut() else {
            return Vec::new();
        };
        let Some(block) = turn.blocks.remove(&index) else {
            return Vec::new();
        };
        match block {
            StreamBlock::Text { item_id, text } => {
                self.item_completed(agent_message(item_id, text))
            }
            StreamBlock::Thinking { item_id, text } => {
                self.item_completed(ThreadItemPayload::Reasoning {
                    id: item_id,
                    summary: Vec::new(),
                    content: vec![text],
                })
            }
            StreamBlock::Tool { mut call, json } => {
                call.input =
                    serde_json::from_str(&json).unwrap_or(Value::Object(Default::default()));
                self.start_tool(call)
            }
            StreamBlock::Other => Vec::new(),
        }
    }

    fn start_tool(&mut self, call: ToolCall) -> Vec<ServerNotification> {
        let mut events = if is_agent_tool(&call.name) {
            self.spawn_subagent(&call)
        } else {
            self.item_started(tool_item(&call, &self.cwd, Progress::Running))
        };
        if call.name == "TodoWrite" {
            events.extend(self.plan_update(&call.input));
        }
        if let Some(turn) = self.turn.as_mut() {
            turn.tools.insert(call.id.clone(), call);
        }
        events
    }

    /// Claude Code's todo list, shown as the turn's plan.
    fn plan_update(&self, input: &Value) -> Option<ServerNotification> {
        let plan = input
            .get("todos")?
            .as_array()?
            .iter()
            .map(|todo| {
                let field = |key: &str| todo.get(key).and_then(Value::as_str).unwrap_or_default();
                let status = match field("status") {
                    "completed" => TurnPlanStepStatus::Completed,
                    "in_progress" => TurnPlanStepStatus::InProgress,
                    _ => TurnPlanStepStatus::Pending,
                };
                TurnPlanStep {
                    step: field("content").to_string(),
                    status,
                }
            })
            .collect();
        Some(ServerNotification::TurnPlanUpdated(
            TurnPlanUpdatedNotification {
                thread_id: self.thread_id.clone(),
                turn_id: self.turn_id(),
                explanation: None,
                plan,
            },
        ))
    }

    /// Handles a complete model response. Blocks already streamed are skipped;
    /// responses that arrived without streaming are emitted whole.
    pub(super) fn assistant(
        &mut self,
        message_id: &str,
        content: &[ContentBlock],
        usage: &Usage,
    ) -> Vec<ServerNotification> {
        let mut events = self.ensure_turn();
        let streamed = self
            .turn
            .as_ref()
            .is_some_and(|turn| turn.streamed_messages.iter().any(|id| id == message_id));
        if let Some(turn) = self.turn.as_mut() {
            turn.last_usage = breakdown(usage);
        }
        if streamed {
            return events;
        }
        for (index, block) in content.iter().enumerate() {
            let item_id = format!("{message_id}:{index}");
            match block {
                ContentBlock::Text { text } if !text.trim().is_empty() => {
                    let item = agent_message(item_id, text.clone());
                    events.extend(self.item_started(item.clone()));
                    events.extend(self.item_completed(item));
                }
                ContentBlock::Thinking { thinking } if !thinking.trim().is_empty() => {
                    let item = ThreadItemPayload::Reasoning {
                        id: item_id,
                        summary: Vec::new(),
                        content: vec![thinking.clone()],
                    };
                    events.extend(self.item_started(item.clone()));
                    events.extend(self.item_completed(item));
                }
                ContentBlock::ToolUse { id, name, input } => {
                    events.extend(self.start_tool(ToolCall {
                        id: id.clone(),
                        name: name.clone(),
                        input: input.clone(),
                    }));
                }
                _ => {}
            }
        }
        events
    }

    pub(super) fn tool_results(
        &mut self,
        content: &[ContentBlock],
        structured: Option<&Value>,
    ) -> Vec<ServerNotification> {
        let mut events = Vec::new();
        for block in content {
            let ContentBlock::ToolResult {
                tool_use_id,
                content,
                is_error,
            } = block
            else {
                continue;
            };
            let Some(call) = self
                .turn
                .as_mut()
                .and_then(|turn| turn.tools.remove(tool_use_id))
            else {
                continue;
            };
            if is_agent_tool(&call.name) {
                let summary = result_text(content);
                events.extend(self.complete_agent_call(&call, *is_error, structured, summary));
                continue;
            }
            if !*is_error && self.defer_to_background(&call, structured) {
                continue;
            }
            let outcome = ToolOutcome {
                content,
                is_error: *is_error,
                structured,
            };
            let item = tool_item(&call, &self.cwd, Progress::Finished(outcome));
            events.extend(self.item_completed(item));
        }
        events
    }
}
