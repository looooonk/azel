//! Translates a live Claude Code session into the app-server notifications the
//! TUI already understands: turn and item lifecycles, streaming deltas, token
//! usage, model activity for output-speed estimates, and rate limits.

use crate::items::Progress;
use crate::items::ToolCall;
use crate::items::ToolOutcome;
use crate::items::tool_item;
use crate::usage::rate_limit_snapshot;
use azel_claude_code::protocol::OutputMessage;
use azel_claude_code::protocol::ResultMessage;
use azel_claude_code::protocol::SystemMessage;
use azel_claude_code::protocol::Usage;
use codex_app_server_protocol::AccountRateLimitsUpdatedNotification;
use codex_app_server_protocol::ErrorNotification;
use codex_app_server_protocol::ItemCompletedNotification;
use codex_app_server_protocol::ItemStartedNotification;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ThreadItem;
use codex_app_server_protocol::ThreadItemPayload;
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
use codex_utils_absolute_path::AbsolutePathBuf;
use serde_json::Value;
use std::collections::HashMap;
use std::collections::VecDeque;

mod queue;
mod stream;
mod subagents;
mod tasks;

pub(crate) use queue::PendingTurn;
pub(crate) use subagents::SubagentRecord;
pub(crate) use subagents::agent_name;
pub(crate) use subagents::is_agent_tool;
pub use tasks::BackgroundTask;
pub use tasks::TaskKind;
pub use tasks::TaskStatus;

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
    /// The `Agent` call whose messages this translator handles; `None` for
    /// the session itself.
    scope: Option<String>,
    /// The agent path: `/root` for the session.
    path: String,
    /// Subagents by the ID of the `Agent` call that started them.
    subagents: HashMap<String, subagents::Subagent>,
    spawned: usize,
    /// A subagent thread's turns, kept for its agent view.
    history: Option<Vec<Turn>>,
    tasks: Vec<tasks::BackgroundTask>,
    /// The model of the latest response, which subagents inherit by default.
    model: Option<String>,
    /// Tool calls whose work continues in the background, by tool-use ID.
    waiting: HashMap<String, tasks::Waiting>,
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
            scope: None,
            path: "/root".to_string(),
            subagents: HashMap::new(),
            spawned: 0,
            history: None,
            tasks: Vec::new(),
            model: None,
            waiting: HashMap::new(),
        }
    }

    /// Whether a turn is running.
    pub(crate) fn is_busy(&self) -> bool {
        self.turn.is_some()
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

    fn open_turn(&mut self, id: String) -> Vec<ServerNotification> {
        let now = now_ms();
        let mut events = vec![ServerNotification::TurnStarted(TurnStartedNotification {
            thread_id: self.thread_id.clone(),
            turn: self.turn_record(&id, TurnStatus::InProgress, now, None),
        })];
        events.extend(self.status(ThreadStatus::Active {
            active_flags: Vec::new(),
        }));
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

    /// The session's status while it waits for the user, or after it stops waiting.
    pub(crate) fn waiting_status(
        &self,
        flag: Option<codex_app_server_protocol::ThreadActiveFlag>,
    ) -> Option<ServerNotification> {
        self.turn.as_ref()?;
        self.status(ThreadStatus::Active {
            active_flags: flag.into_iter().collect(),
        })
    }

    /// Records that the user stopped the running turn, so it ends as interrupted.
    pub(crate) fn mark_interrupted(&mut self) {
        if let Some(turn) = self.turn.as_mut() {
            turn.interrupted = true;
        }
    }

    /// Translates one message from Claude Code.
    pub(crate) fn translate(&mut self, message: &OutputMessage) -> Translation {
        if let Some(scope) = subagents::parent_of(message)
            && self.scope.as_deref() != Some(scope)
        {
            return self.translate_for_subagent(scope, message);
        }
        if let OutputMessage::Result(result) = message {
            return self.finish_turn(result);
        }
        let events = match message {
            OutputMessage::StreamEvent(event) => self.stream_event(&event.event),
            OutputMessage::Assistant(assistant) => {
                self.model = Some(assistant.message.model.clone());
                self.assistant(
                    &assistant.message.id,
                    &assistant.message.content,
                    &assistant.message.usage,
                )
            }
            OutputMessage::User(user) => {
                self.tool_results(&user.message.content, user.tool_use_result.as_ref())
            }
            OutputMessage::System(SystemMessage::Other { subtype, raw })
                if subtype.starts_with("task_") || subtype == "background_tasks_changed" =>
            {
                self.task_event(subtype, raw)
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
            ..turn.last_usage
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
                events.extend(self.status(ThreadStatus::Idle));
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
                content_token_count: None,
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

    fn status(&self, status: ThreadStatus) -> Option<ServerNotification> {
        // Subagent threads are not sessions; only the session reports status.
        self.scope.is_none().then(|| {
            ServerNotification::ThreadStatusChanged(ThreadStatusChangedNotification {
                thread_id: self.thread_id.clone(),
                status,
            })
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
