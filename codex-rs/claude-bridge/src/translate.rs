//! Translates a live Claude Code session into the app-server notifications the
//! TUI already understands: turn and item lifecycles, streaming deltas, token
//! usage, model activity for output-speed estimates, and rate limits.

use crate::history::agent_message;
use crate::items::Progress;
use crate::items::ToolCall;
use crate::items::ToolOutcome;
use crate::items::tool_item;
use crate::usage::rate_limit_snapshot;
use azel_claude_code::protocol::ContentBlock;
use azel_claude_code::protocol::ContentDelta;
use azel_claude_code::protocol::OutputMessage;
use azel_claude_code::protocol::ResultMessage;
use azel_claude_code::protocol::StreamEventPayload;
use azel_claude_code::protocol::SystemMessage;
use azel_claude_code::protocol::Usage;
use codex_app_server_protocol::AccountRateLimitsUpdatedNotification;
use codex_app_server_protocol::AgentMessageDeltaNotification;
use codex_app_server_protocol::ErrorNotification;
use codex_app_server_protocol::ItemCompletedNotification;
use codex_app_server_protocol::ItemStartedNotification;
use codex_app_server_protocol::QueuedSubmission;
use codex_app_server_protocol::ReasoningTextDeltaNotification;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ThreadItem;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::ThreadQueueChangedNotification;
use codex_app_server_protocol::ThreadStatus;
use codex_app_server_protocol::ThreadStatusChangedNotification;
use codex_app_server_protocol::ThreadTokenUsage;
use codex_app_server_protocol::ThreadTokenUsageUpdatedNotification;
use codex_app_server_protocol::TokenUsageBreakdown;
use codex_app_server_protocol::Turn;
use codex_app_server_protocol::TurnCompletedNotification;
use codex_app_server_protocol::TurnError;
use codex_app_server_protocol::TurnItemsView;
use codex_app_server_protocol::TurnModelActivity;
use codex_app_server_protocol::TurnModelActivityNotification;
use codex_app_server_protocol::TurnStartedNotification;
use codex_app_server_protocol::TurnStatus;
use codex_app_server_protocol::UserInput;
use codex_utils_absolute_path::AbsolutePathBuf;
use serde_json::Value;
use std::collections::HashMap;
use std::collections::VecDeque;

/// Characters per token used to estimate streamed tool input.
const CHARS_PER_TOKEN: f64 = 4.0;

/// Per-session translation state.
pub(crate) struct Translator {
    thread_id: String,
    cwd: AbsolutePathBuf,
    turn: Option<ActiveTurn>,
    /// Turns the user queued while another was running, oldest first.
    queued: VecDeque<PendingTurn>,
    total: TokenUsageBreakdown,
    context_window: Option<i64>,
}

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
            id: self.id.clone(),
            input: self.input.clone(),
            client_user_message_id: self.client_id.clone(),
        }
    }
}

/// The result of translating one message from Claude Code.
#[derive(Debug, Default)]
pub(crate) struct Translation {
    pub(crate) events: Vec<ServerNotification>,
    /// A queued turn that just started and must now be sent to Claude Code.
    pub(crate) send: Option<PendingTurn>,
}

struct ActiveTurn {
    id: String,
    started_at_ms: i64,
    /// Content blocks of the message being streamed, by block index.
    blocks: HashMap<u32, StreamBlock>,
    message_id: String,
    /// Messages whose blocks were already emitted while streaming.
    streamed_messages: Vec<String>,
    /// Tool calls waiting for results, by tool-use ID.
    tools: HashMap<String, ToolCall>,
    last_usage: TokenUsageBreakdown,
    interrupted: bool,
}

enum StreamBlock {
    Text { item_id: String, text: String },
    Thinking { item_id: String, text: String },
    Tool { call: ToolCall, json: String },
    Other,
}

impl Translator {
    pub(crate) fn new(thread_id: String, cwd: AbsolutePathBuf) -> Self {
        Self {
            thread_id,
            cwd,
            turn: None,
            queued: VecDeque::new(),
            total: empty_usage(),
            context_window: None,
        }
    }

    /// Whether a turn is running.
    pub(crate) fn is_busy(&self) -> bool {
        self.turn.is_some()
    }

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

    /// The running turn's ID, opening a turn for output Azel did not request.
    pub(crate) fn current_turn(&mut self) -> (String, Vec<ServerNotification>) {
        let events = self.ensure_turn();
        (self.turn_id(), events)
    }

    pub(crate) fn cwd(&self) -> &AbsolutePathBuf {
        &self.cwd
    }

    pub(crate) fn thread_id(&self) -> &str {
        &self.thread_id
    }

    /// Ends the running turn because Claude Code exited.
    pub(crate) fn process_exited(&mut self, message: String) -> Vec<ServerNotification> {
        let result = ResultMessage {
            subtype: "error_during_execution".to_string(),
            is_error: true,
            session_id: self.thread_id.clone(),
            result: Some(message),
            num_turns: 0,
            duration_ms: 0,
            total_cost_usd: None,
            stop_reason: None,
            usage: Usage::default(),
            permission_denials: Vec::new(),
            model_usage: Value::Null,
        };
        let mut events = self.finish_turn(&result).events;
        events.retain(|event| !matches!(event, ServerNotification::TurnStarted(_)));
        events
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

    fn open_turn(&mut self, id: String) -> Vec<ServerNotification> {
        let now = now_ms();
        let events = vec![
            ServerNotification::TurnStarted(TurnStartedNotification {
                thread_id: self.thread_id.clone(),
                turn: self.turn_record(&id, TurnStatus::InProgress, now, None),
            }),
            self.status(ThreadStatus::Active {
                active_flags: Vec::new(),
            }),
        ];
        self.turn = Some(ActiveTurn {
            id,
            started_at_ms: now,
            blocks: HashMap::new(),
            message_id: String::new(),
            streamed_messages: Vec::new(),
            tools: HashMap::new(),
            last_usage: empty_usage(),
            interrupted: false,
        });
        events
    }

    /// Records that the user stopped the running turn, so it ends as interrupted.
    pub(crate) fn mark_interrupted(&mut self) {
        if let Some(turn) = self.turn.as_mut() {
            turn.interrupted = true;
        }
    }

    fn queue_changed(&self) -> ServerNotification {
        ServerNotification::ThreadQueueChanged(ThreadQueueChangedNotification {
            thread_id: self.thread_id.clone(),
        })
    }

    /// Translates one message from Claude Code.
    pub(crate) fn translate(&mut self, message: &OutputMessage) -> Translation {
        if let OutputMessage::Result(result) = message {
            return self.finish_turn(result);
        }
        let events = match message {
            OutputMessage::StreamEvent(event) if event.parent_tool_use_id.is_none() => {
                self.stream_event(&event.event)
            }
            OutputMessage::Assistant(assistant) if assistant.parent_tool_use_id.is_none() => self
                .assistant(
                    &assistant.message.id,
                    &assistant.message.content,
                    &assistant.message.usage,
                ),
            OutputMessage::User(user) if user.parent_tool_use_id.is_none() => {
                self.tool_results(&user.message.content, user.tool_use_result.as_ref())
            }
            OutputMessage::RateLimit(event) => vec![ServerNotification::AccountRateLimitsUpdated(
                AccountRateLimitsUpdatedNotification {
                    rate_limits: rate_limit_snapshot(&event.rate_limit_info),
                },
            )],
            OutputMessage::System(SystemMessage::Other { subtype, raw })
                if subtype == "compact_boundary" =>
            {
                let mut events = self.ensure_turn();
                let id = raw
                    .get("uuid")
                    .and_then(Value::as_str)
                    .unwrap_or("compaction")
                    .to_string();
                let item = ThreadItemPayload::ContextCompaction { id };
                events.extend(self.item_started(item.clone()));
                events.extend(self.item_completed(item));
                events
            }
            _ => Vec::new(),
        };
        Translation { events, send: None }
    }

    fn stream_event(&mut self, event: &StreamEventPayload) -> Vec<ServerNotification> {
        let mut events = self.ensure_turn();
        let Some(turn) = self.turn.as_mut() else {
            return events;
        };
        match event {
            StreamEventPayload::MessageStart { message } => {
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
                        item_id: item_id.clone(),
                        text: String::new(),
                    },
                    ContentBlock::Thinking { .. } => StreamBlock::Thinking {
                        item_id: item_id.clone(),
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
                json.push_str(fragment);
                let estimated_tokens = fragment.chars().count() as f64 / CHARS_PER_TOKEN;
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
        let item = tool_item(&call, &self.cwd, Progress::Running);
        if let Some(turn) = self.turn.as_mut() {
            turn.tools.insert(call.id.clone(), call);
        }
        self.item_started(item)
    }

    /// Handles a complete model response. Blocks already streamed are skipped;
    /// responses that arrived without streaming are emitted whole.
    fn assistant(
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

    fn tool_results(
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

    fn finish_turn(&mut self, result: &ResultMessage) -> Translation {
        let Some(turn) = self.turn.take() else {
            return Translation::default();
        };
        let mut events = Vec::new();
        // Tools that never reported a result were cut short.
        let interrupted = Value::String("Interrupted".to_string());
        for call in turn.tools.values() {
            let outcome = ToolOutcome {
                content: &interrupted,
                is_error: true,
                structured: None,
            };
            let item = tool_item(call, &self.cwd, Progress::Finished(outcome));
            events.extend(self.item_completed_in(&turn.id, item));
        }
        let status = if turn.interrupted {
            TurnStatus::Interrupted
        } else if result.subtype == "success" && !result.is_error {
            TurnStatus::Completed
        } else if result.subtype.contains("interrupt")
            || result.stop_reason.as_deref() == Some("interrupted")
        {
            TurnStatus::Interrupted
        } else if result.is_error {
            TurnStatus::Failed
        } else {
            TurnStatus::Interrupted
        };
        let error = (status == TurnStatus::Failed).then(|| TurnError {
            message: result
                .result
                .clone()
                .unwrap_or_else(|| result.subtype.replace('_', " ")),
            codex_error_info: None,
            additional_details: None,
            misalignment: None,
        });
        if let Some(error) = &error {
            events.push(ServerNotification::Error(ErrorNotification {
                error: error.clone(),
                will_retry: false,
                thread_id: self.thread_id.clone(),
                turn_id: turn.id.clone(),
            }));
        }
        let window = result
            .model_usage
            .as_object()
            .into_iter()
            .flat_map(|models| models.values())
            .filter_map(|usage| usage.get("contextWindow").and_then(Value::as_i64))
            .max();
        if window.is_some() {
            self.context_window = window;
        }
        let turn_output = breakdown(&result.usage);
        add_usage(&mut self.total, &turn_output);
        let last = TokenUsageBreakdown {
            // The context in use is the latest request's full prompt plus its reply.
            ..turn.last_usage.clone()
        };
        events.push(ServerNotification::ThreadTokenUsageUpdated(
            ThreadTokenUsageUpdatedNotification {
                thread_id: self.thread_id.clone(),
                turn_id: turn.id.clone(),
                token_usage: ThreadTokenUsage {
                    total: self.total.clone(),
                    last,
                    model_context_window: self.context_window,
                },
            },
        ));
        let mut record = self.turn_record(&turn.id, status, turn.started_at_ms, error);
        record.duration_ms = Some(i64::try_from(result.duration_ms).unwrap_or(i64::MAX));
        events.push(ServerNotification::TurnCompleted(
            TurnCompletedNotification {
                thread_id: self.thread_id.clone(),
                turn: record,
            },
        ));
        match self.start_next_queued() {
            Some((next, started)) => {
                events.extend(started);
                Translation {
                    events,
                    send: Some(next),
                }
            }
            None => {
                events.push(self.status(ThreadStatus::Idle));
                Translation { events, send: None }
            }
        }
    }

    /// Output Claude Code produced outside an Azel turn, such as after `/compact`,
    /// still belongs to a turn so the TUI can show it.
    fn ensure_turn(&mut self) -> Vec<ServerNotification> {
        if self.turn.is_some() {
            return Vec::new();
        }
        self.open_turn(uuid::Uuid::new_v4().to_string())
    }

    fn turn_id(&self) -> String {
        self.turn
            .as_ref()
            .map(|turn| turn.id.clone())
            .unwrap_or_default()
    }

    fn item_started(&self, payload: ThreadItemPayload) -> Vec<ServerNotification> {
        let now = now_ms();
        vec![ServerNotification::ItemStarted(ItemStartedNotification {
            item: ThreadItem {
                payload,
                started_at_ms: Some(now),
                completed_at_ms: None,
            },
            thread_id: self.thread_id.clone(),
            turn_id: self.turn_id(),
            started_at_ms: now,
        })]
    }

    fn item_completed(&self, payload: ThreadItemPayload) -> Vec<ServerNotification> {
        self.item_completed_in(&self.turn_id(), payload)
    }

    fn item_completed_in(
        &self,
        turn_id: &str,
        payload: ThreadItemPayload,
    ) -> Vec<ServerNotification> {
        let now = now_ms();
        vec![ServerNotification::ItemCompleted(
            ItemCompletedNotification {
                item: ThreadItem {
                    payload,
                    started_at_ms: None,
                    completed_at_ms: Some(now),
                },
                thread_id: self.thread_id.clone(),
                turn_id: turn_id.to_string(),
                completed_at_ms: now,
            },
        )]
    }

    fn activity(&self, activity: TurnModelActivity) -> ServerNotification {
        ServerNotification::TurnModelActivity(TurnModelActivityNotification {
            thread_id: self.thread_id.clone(),
            turn_id: self.turn_id(),
            activity,
        })
    }

    fn status(&self, status: ThreadStatus) -> ServerNotification {
        ServerNotification::ThreadStatusChanged(ThreadStatusChangedNotification {
            thread_id: self.thread_id.clone(),
            status,
        })
    }

    fn turn_record(
        &self,
        id: &str,
        status: TurnStatus,
        started_at_ms: i64,
        error: Option<TurnError>,
    ) -> Turn {
        let completed = status != TurnStatus::InProgress;
        Turn {
            id: id.to_string(),
            root_turn_id: None,
            items: Vec::new(),
            items_view: TurnItemsView::NotLoaded,
            status,
            error,
            started_at: Some(started_at_ms / 1000),
            completed_at: completed.then(|| now_ms() / 1000),
            duration_ms: completed.then(|| now_ms() - started_at_ms),
        }
    }
}

/// Converts Claude Code's usage counters into Codex's breakdown.
pub(crate) fn breakdown(usage: &Usage) -> TokenUsageBreakdown {
    let count = |value: u64| i64::try_from(value).unwrap_or(i64::MAX);
    let input = count(
        usage.input_tokens + usage.cache_creation_input_tokens + usage.cache_read_input_tokens,
    );
    let output = count(usage.output_tokens);
    TokenUsageBreakdown {
        total_tokens: input.saturating_add(output),
        input_tokens: input,
        cached_input_tokens: count(usage.cache_read_input_tokens),
        cache_write_input_tokens: count(usage.cache_creation_input_tokens),
        output_tokens: output,
        reasoning_output_tokens: 0,
    }
}

fn add_usage(total: &mut TokenUsageBreakdown, turn: &TokenUsageBreakdown) {
    total.total_tokens += turn.total_tokens;
    total.input_tokens += turn.input_tokens;
    total.cached_input_tokens += turn.cached_input_tokens;
    total.cache_write_input_tokens += turn.cache_write_input_tokens;
    total.output_tokens += turn.output_tokens;
    total.reasoning_output_tokens += turn.reasoning_output_tokens;
}

fn empty_usage() -> TokenUsageBreakdown {
    breakdown(&Usage::default())
}

pub(crate) fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

#[cfg(test)]
#[path = "translate_tests.rs"]
mod tests;
