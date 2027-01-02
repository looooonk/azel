//! How turns end: in step with Antigravity's prompt results, after a
//! replayed history, or when its process fails.

use super::ActiveTurn;
use super::PendingTurn;
use super::Translator;
use crate::items::Outcome;
use crate::items::tool_item;
use azel_antigravity::AntigravityError;
use azel_antigravity::protocol::PromptResponse;
use azel_antigravity::protocol::PromptUsage;
use azel_antigravity::protocol::StopReason;
use codex_app_server_protocol::ErrorNotification;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::ThreadStatus;
use codex_app_server_protocol::ThreadTokenUsage;
use codex_app_server_protocol::ThreadTokenUsageUpdatedNotification;
use codex_app_server_protocol::TokenUsageBreakdown;
use codex_app_server_protocol::Turn;
use codex_app_server_protocol::TurnCompletedNotification;
use codex_app_server_protocol::TurnError;
use codex_app_server_protocol::TurnItemsView;
use codex_app_server_protocol::TurnModelActivity;
use codex_app_server_protocol::TurnStatus;
use codex_app_server_protocol::UserInput;
use std::collections::BTreeSet;
use std::collections::HashMap;
use std::collections::HashSet;
use std::collections::VecDeque;

/// What a session must send next after a prompt returned.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Send {
    /// A message the user sent into the running turn.
    Steer(PendingTurn),
    /// The next queued turn, which the session is now reserved for. It must
    /// be announced once sent, or abandoned if it cannot be.
    Queued(PendingTurn),
}

/// The result of a prompt returning.
#[derive(Debug, Default)]
pub(crate) struct Translation {
    pub(crate) events: Vec<ServerNotification>,
    pub(crate) send: Option<Send>,
}

impl Translator {
    /// Starts rebuilding the history from a `session/load` replay.
    pub(crate) fn begin_replay(&mut self) {
        self.replaying = true;
        self.history.clear();
        self.fork_points.clear();
        self.turn = None;
    }

    /// Ends a replay, keeping the turns it rebuilt.
    pub(crate) fn end_replay(&mut self) {
        self.end_replayed_turn();
        self.replaying = false;
    }

    pub(super) fn end_replayed_turn(&mut self) {
        let _ = self.close_text();
        if let Some(mut turn) = self.turn.take() {
            turn.started_at_ms = 0;
            let mut record = turn.record(TurnStatus::Completed);
            record.items = turn.items;
            self.history.push(record);
        }
    }

    /// Records that the user asked to stop the running turn, so it ends as
    /// interrupted. Returns the IDs of the tool calls still waiting for
    /// permission, whose requests must be answered as cancelled.
    pub(crate) fn mark_interrupted(&mut self) -> Option<Vec<String>> {
        let turn = self.running_mut()?;
        turn.interrupted = true;
        Some(std::mem::take(&mut turn.waiting).into_iter().collect())
    }

    /// Handles the end of a prompt: sends the next steering message, or ends
    /// the turn and moves on to the next queued one.
    ///
    /// Only a reply that ended by itself is followed by the turn's steering
    /// messages. Otherwise they go to the front of the queue, which continues
    /// after an interrupted turn and waits for the user after a failed one.
    pub(crate) fn prompt_returned(
        &mut self,
        result: &Result<PromptResponse, AntigravityError>,
    ) -> Translation {
        let Some(turn) = self.turn.as_mut() else {
            return Translation::default();
        };
        if let Ok(response) = result
            && let Some(usage) = &response.usage
        {
            let usage = breakdown(usage);
            add_usage(&mut turn.usage, &usage);
            add_usage(&mut self.total, &usage);
        } else {
            turn.complete_usage = false;
        }
        let (status, error) = turn_end(result, turn.interrupted);
        if status == TurnStatus::Completed
            && let Some(next) = turn.steers.pop_front()
        {
            return Translation {
                events: self.close_text().into_iter().collect(),
                send: Some(Send::Steer(next)),
            };
        }
        let steers = std::mem::take(&mut turn.steers);
        let failed_turn = status == TurnStatus::Failed;
        let mut events = self.finish_turn(status, error);
        if !steers.is_empty() {
            // Prepend in send order without moving the rest of the queue.
            for pending in steers.into_iter().rev() {
                self.queued.push_front(pending);
            }
            events.push(self.queue_changed());
        }
        let send = (!failed_turn).then(|| self.reserve_next_queued()).flatten();
        if send.is_none() {
            events.push(self.status_event(ThreadStatus::Idle));
        }
        Translation {
            events,
            send: send.map(Send::Queued),
        }
    }

    /// Ends the turn and moves it to the history.
    fn finish_turn(
        &mut self,
        status: TurnStatus,
        error: Option<TurnError>,
    ) -> Vec<ServerNotification> {
        let mut events = Vec::from_iter(self.close_text());
        let Some(turn) = self.turn.as_ref() else {
            return events;
        };
        // Tools that never reported an end were cut short.
        let unfinished: Vec<_> = turn
            .tools
            .values()
            .filter(|(call, _)| Outcome::of(call, /*declined*/ false) == Outcome::Running)
            .map(|(call, _)| {
                let outcome = if turn.declined.contains(&call.tool_call_id) {
                    Outcome::Declined
                } else {
                    Outcome::Failed
                };
                tool_item(call, &self.cwd, outcome)
            })
            .collect();
        for item in unfinished {
            events.extend(self.item_completed(item));
        }
        if let Some(turn) = &self.turn
            && turn.complete_usage
            && turn.usage.output_tokens > 0
        {
            events.extend(self.activity(TurnModelActivity::Usage {
                output_tokens: turn.usage.output_tokens,
            }));
        }
        let Some(turn) = self.turn.take() else {
            return events;
        };
        if let Some(error) = &error {
            events.push(ServerNotification::Error(ErrorNotification {
                error: error.clone(),
                will_retry: false,
                thread_id: self.thread_id.clone(),
                turn_id: turn.id.clone(),
            }));
        }
        let last = match self.context {
            Some((used, _)) => TokenUsageBreakdown {
                total_tokens: used,
                input_tokens: used,
                ..empty_usage()
            },
            None => turn.usage.clone(),
        };
        events.push(ServerNotification::ThreadTokenUsageUpdated(
            ThreadTokenUsageUpdatedNotification {
                thread_id: self.thread_id.clone(),
                turn_id: turn.id.clone(),
                token_usage: ThreadTokenUsage {
                    total: self.total.clone(),
                    last,
                    model_context_window: self.context.map(|(_, size)| size),
                },
            },
        ));
        let mut record = turn.record(status);
        record.error = error;
        events.push(ServerNotification::TurnCompleted(
            TurnCompletedNotification {
                thread_id: self.thread_id.clone(),
                turn: record.clone(),
            },
        ));
        record.items = turn.items;
        self.history.push(record);
        events
    }
}

impl ActiveTurn {
    pub(super) fn new(id: String, started_at_ms: i64) -> Self {
        Self {
            id,
            started_at_ms,
            items: Vec::new(),
            open: None,
            tools: HashMap::new(),
            declined: HashSet::new(),
            waiting: BTreeSet::new(),
            steers: VecDeque::new(),
            prompts: 0,
            usage: empty_usage(),
            complete_usage: true,
            foreground_tools: HashSet::new(),
            interrupted: false,
            held: None,
        }
    }

    /// The turn's next user message, numbered by the prompts sent before it.
    /// The first has no number, like the only one of a replayed turn.
    pub(super) fn user_item(
        &self,
        client_id: Option<String>,
        content: Vec<UserInput>,
    ) -> ThreadItemPayload {
        let id = match self.prompts {
            0 => format!("{}:user", self.id),
            sent => format!("{}:user{sent}", self.id),
        };
        ThreadItemPayload::UserMessage {
            id,
            client_id,
            content,
        }
    }

    /// The turn as the app-server reports it, without its items. A
    /// replayed turn has no times: ACP does not replay them.
    pub(super) fn record(&self, status: TurnStatus) -> Turn {
        let completed = status != TurnStatus::InProgress;
        let timed = self.started_at_ms > 0;
        let now = now_ms();
        Turn {
            client_turn_id: None,
            id: self.id.clone(),
            root_turn_id: None,
            items: Vec::new(),
            items_view: TurnItemsView::Full,
            status,
            error: None,
            started_at: timed.then_some(self.started_at_ms / 1000),
            completed_at: (timed && completed).then_some(now / 1000),
            duration_ms: (timed && completed).then_some(now - self.started_at_ms),
        }
    }
}

/// How a turn ends if the prompt that returned was its last. A stop the user
/// asked for outweighs whatever Antigravity answered.
fn turn_end(
    result: &Result<PromptResponse, AntigravityError>,
    interrupted: bool,
) -> (TurnStatus, Option<TurnError>) {
    if interrupted {
        return (TurnStatus::Interrupted, None);
    }
    let response = match result {
        Ok(response) => response,
        Err(error) => return failed(&error.to_string()),
    };
    match response.stop() {
        StopReason::EndTurn => (TurnStatus::Completed, None),
        StopReason::Cancelled => (TurnStatus::Interrupted, None),
        StopReason::MaxTokens => failed("The reply reached the model's output limit."),
        StopReason::MaxTurnRequests => {
            failed("Antigravity reached its limit of model requests for one turn.")
        }
        StopReason::Refusal => failed("The model declined to continue this request."),
        StopReason::Other => failed(&format!(
            "Antigravity ended the turn ({}).",
            response.stop_reason
        )),
    }
}

fn failed(message: &str) -> (TurnStatus, Option<TurnError>) {
    (
        TurnStatus::Failed,
        Some(TurnError {
            message: message.to_string(),
            codex_error_info: None,
            additional_details: None,
            misalignment: None,
        }),
    )
}

fn breakdown(usage: &PromptUsage) -> TokenUsageBreakdown {
    TokenUsageBreakdown {
        total_tokens: if usage.total_tokens > 0 {
            usage.total_tokens
        } else {
            usage.input_tokens + usage.output_tokens
        },
        input_tokens: usage.input_tokens,
        cached_input_tokens: usage.cached_read_tokens,
        cache_write_input_tokens: usage.cached_write_tokens,
        output_tokens: usage.output_tokens,
        reasoning_output_tokens: usage.thought_tokens,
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

pub(super) fn empty_usage() -> TokenUsageBreakdown {
    TokenUsageBreakdown {
        total_tokens: 0,
        input_tokens: 0,
        cached_input_tokens: 0,
        cache_write_input_tokens: 0,
        output_tokens: 0,
        reasoning_output_tokens: 0,
    }
}

pub(crate) fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

#[cfg(test)]
#[path = "turns_tests.rs"]
mod tests;
