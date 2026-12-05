//! Translates a live Claude Code session into the app-server notifications the
//! TUI already understands: turn and item lifecycles, streaming deltas, token
//! usage, model activity for output-speed estimates, and rate limits.

use crate::items::ToolCall;
use crate::usage::rate_limit_snapshot;
use azel_claude_code::protocol::OutputMessage;
use azel_claude_code::protocol::SystemMessage;
use azel_claude_code::protocol::Usage;
use codex_app_server_protocol::AccountRateLimitsUpdatedNotification;
use codex_app_server_protocol::ItemCompletedNotification;
use codex_app_server_protocol::ItemStartedNotification;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ThreadItem;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::ThreadStatus;
use codex_app_server_protocol::ThreadStatusChangedNotification;
use codex_app_server_protocol::TokenUsageBreakdown;
use codex_app_server_protocol::Turn;
use codex_app_server_protocol::TurnError;
use codex_app_server_protocol::TurnItemsView;
use codex_app_server_protocol::TurnModelActivity;
use codex_app_server_protocol::TurnModelActivityNotification;
use codex_app_server_protocol::TurnStatus;
use codex_utils_absolute_path::AbsolutePathBuf;
use serde_json::Value;
use std::collections::HashMap;
use std::collections::VecDeque;

mod queue;
mod stream;
mod subagent_archive;
mod subagents;
mod tasks;
mod turns;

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
    context_window: Option<(Option<String>, i64)>,
    /// The `Agent` call whose messages this translator handles; `None` for
    /// the session itself.
    scope: Option<String>,
    /// The agent path: `/root` for the session.
    path: String,
    /// Subagents by the ID of the `Agent` call that started them.
    subagents: HashMap<String, subagents::Subagent>,
    spawned: usize,
    /// The session's finished subagents that are still kept, by the ID of
    /// their `Agent` call, the one that finished first in front.
    finished_subagents: VecDeque<String>,
    /// The thread IDs of subagents that are no longer kept, by the ID of
    /// their `Agent` call. Their turns are read from Claude Code's
    /// transcripts, or from `archived_subagents` in a session without one.
    released_subagents: HashMap<String, String>,
    /// The turns of released subagents that no transcript holds.
    archived_subagents: subagent_archive::SubagentArchive,
    /// The thread's turns, kept when no transcript can supply them later: a
    /// subagent's for its agent view, and a session's that Claude Code does
    /// not store.
    history: Option<Vec<Turn>>,
    tasks: Vec<tasks::BackgroundTask>,
    /// Changes whenever `tasks` does.
    tasks_revision: u64,
    /// The model of the latest response, which subagents inherit by default.
    model: Option<String>,
    /// Tool calls whose work continues in the background, by tool-use ID.
    waiting: HashMap<String, tasks::Waiting>,
}

/// The result of translating one message from Claude Code.
#[derive(Debug, Default)]
pub(crate) struct Translation {
    pub(crate) events: Vec<ServerNotification>,
    /// A queued turn the session is now reserved for. It must be sent to
    /// Claude Code and then announced, or abandoned if it cannot be sent.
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
    /// The user turn this was reserved for, until its start is reported.
    held: Option<queue::Held>,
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
            finished_subagents: VecDeque::new(),
            released_subagents: HashMap::new(),
            archived_subagents: subagent_archive::SubagentArchive::default(),
            history: None,
            tasks: Vec::new(),
            tasks_revision: 0,
            model: None,
            waiting: HashMap::new(),
        }
    }

    /// Keeps the thread's own turns after `turns`, for a session Claude Code
    /// stores no transcript of.
    pub(crate) fn with_history(mut self, turns: Vec<Turn>) -> Self {
        self.history = Some(turns);
        self
    }

    /// The turns kept for a thread without a transcript.
    pub(crate) fn history(&self) -> Option<&[Turn]> {
        self.history.as_deref()
    }

    /// Whether a turn is running or about to start.
    pub(crate) fn is_busy(&self) -> bool {
        self.turn.is_some()
    }

    /// Whether closing the process would abandon a turn, queued input, or background work.
    pub(crate) fn has_unfinished_work(&self) -> bool {
        self.is_busy()
            || !self.queued.is_empty()
            || !self.waiting.is_empty()
            || !self.settled()
            || self
                .tasks
                .iter()
                .any(|task| task.status == TaskStatus::Running)
    }

    /// The turn Claude Code is running, which excludes one still being sent.
    pub(crate) fn running_turn_id(&self) -> Option<&str> {
        self.turn
            .as_ref()
            .filter(|turn| turn.held.is_none())
            .map(|turn| turn.id.as_str())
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

    /// Translates one message from Claude Code.
    pub(crate) fn translate(&mut self, message: &OutputMessage) -> Translation {
        if let Some(scope) = subagents::parent_of(message)
            && self.scope.as_deref() != Some(scope)
        {
            return self.translate_for_subagent(scope, message);
        }
        if let OutputMessage::Result(result) = message {
            // A reply can end before the host reports that its turn started.
            let mut events = self.announce_turn();
            events.extend(self.finish_turn(result));
            let send = self.reserve_next_queued();
            if send.is_none() {
                events.extend(self.status(ThreadStatus::Idle));
            }
            return Translation { events, send };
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
