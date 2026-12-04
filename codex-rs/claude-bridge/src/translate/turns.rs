//! How turns open and end: in step with Claude Code's results, or when its
//! process exits.

use super::ActiveTurn;
use super::Translator;
use super::add_usage;
use super::breakdown;
use super::empty_usage;
use super::now_ms;
use crate::items::Progress;
use crate::items::ToolOutcome;
use crate::items::tool_item;
use azel_claude_code::protocol::ResultMessage;
use azel_claude_code::protocol::Usage;
use codex_app_server_protocol::ErrorNotification;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ThreadStatus;
use codex_app_server_protocol::ThreadTokenUsage;
use codex_app_server_protocol::ThreadTokenUsageUpdatedNotification;
use codex_app_server_protocol::TokenUsageBreakdown;
use codex_app_server_protocol::TurnCompletedNotification;
use codex_app_server_protocol::TurnError;
use codex_app_server_protocol::TurnStartedNotification;
use codex_app_server_protocol::TurnStatus;
use serde_json::Value;
use std::collections::HashMap;

impl Translator {
    /// Opens a turn and reports it as started.
    pub(super) fn open_turn(&mut self, id: String) -> Vec<ServerNotification> {
        let now = now_ms();
        let events = self.turn_started(&id, now);
        self.turn = Some(ActiveTurn::new(id, now));
        events
    }

    /// The notifications that report a turn as started.
    pub(super) fn turn_started(&self, id: &str, now: i64) -> Vec<ServerNotification> {
        let mut events = vec![ServerNotification::TurnStarted(TurnStartedNotification {
            thread_id: self.thread_id.clone(),
            turn: self.turn_record(id, TurnStatus::InProgress, now, None),
        })];
        events.extend(self.status(ThreadStatus::Active {
            active_flags: Vec::new(),
        }));
        events
    }

    /// Output Claude Code produced outside an Azel turn, such as after `/compact`,
    /// still belongs to a turn so the TUI can show it. Output for a turn whose
    /// start has not been reported yet reports it first.
    pub(super) fn ensure_turn(&mut self) -> Vec<ServerNotification> {
        if self.turn.is_some() {
            return self.announce_turn();
        }
        self.open_turn(uuid::Uuid::new_v4().to_string())
    }

    /// Records that the user asked to stop the running turn, so it ends as
    /// interrupted. Returns the turn's ID.
    pub(crate) fn mark_interrupted(&mut self) -> Option<String> {
        let turn = self.turn.as_mut()?;
        turn.interrupted = true;
        Some(turn.id.clone())
    }

    /// Takes back [`Translator::mark_interrupted`] when Claude Code did not
    /// stop the turn, so the turn ends as whatever it turns out to be.
    pub(crate) fn clear_interrupted(&mut self, turn_id: &str) {
        if let Some(turn) = self.turn.as_mut().filter(|turn| turn.id == turn_id) {
            turn.interrupted = false;
        }
    }

    /// Ends the running turn because Claude Code exited. Queued turns stay
    /// queued: nothing is left to send them to until the user continues.
    pub(crate) fn process_exited(&mut self, message: String) -> Vec<ServerNotification> {
        // A turn that was never sent is given up by whoever was sending it.
        if self.turn.as_ref().is_none_or(|turn| turn.held.is_some()) {
            return Vec::new();
        }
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
        let mut events = self.finish_turn(&result);
        events.extend(self.status(ThreadStatus::Idle));
        if !self.queued.is_empty() {
            events.push(self.queue_changed());
        }
        events
    }

    /// Ends the running turn with Claude Code's result. The caller decides
    /// what follows: the next queued turn, or an idle session.
    pub(super) fn finish_turn(&mut self, result: &ResultMessage) -> Vec<ServerNotification> {
        let Some(turn) = self.turn.take() else {
            return Vec::new();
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
        if result
            .model_usage
            .as_object()
            .is_some_and(|models| !models.is_empty())
        {
            self.context_window = context_window(&result.model_usage, self.model.as_deref())
                .map(|window| (self.model.clone(), window));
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
                    model_context_window: self
                        .context_window
                        .as_ref()
                        .filter(|(model, _)| model == &self.model)
                        .map(|(_, window)| *window),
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
        events
    }
}

impl ActiveTurn {
    pub(super) fn new(id: String, started_at_ms: i64) -> Self {
        Self {
            id,
            started_at_ms,
            blocks: HashMap::new(),
            message_id: String::new(),
            streamed_messages: Vec::new(),
            tools: HashMap::new(),
            last_usage: empty_usage(),
            interrupted: false,
            held: None,
        }
    }
}

/// The context window of the session's own model, from a result's per-model
/// usage. Subagents can run models with larger windows, which must not
/// stretch the session's meter.
fn context_window(model_usage: &Value, model: Option<&str>) -> Option<i64> {
    let models = model_usage.as_object()?;
    let window = |usage: &Value| usage.get("contextWindow")?.as_i64().filter(|n| *n > 0);
    if let Some(usage) = model.and_then(|name| models.get(name)) {
        return window(usage);
    }
    // Claude can report the same model with or without its context suffix.
    // An ambiguous result has no reliable denominator for the meter.
    fn base(name: &str) -> &str {
        name.split_once('[').map_or(name, |(base, _)| base)
    }
    let mut candidates = models
        .iter()
        .filter(|(key, _)| model.is_none_or(|name| base(key) == base(name)))
        .map(|(_, usage)| window(usage));
    let first = candidates.next()??;
    candidates
        .all(|other| other == Some(first))
        .then_some(first)
}
