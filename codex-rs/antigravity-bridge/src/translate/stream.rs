//! What Antigravity produces during a turn: streamed messages and thoughts,
//! tool cards, plans, and whether the model is generating or waiting.

use super::ActiveTurn;
use super::Translator;
use super::turns::now_ms;
use crate::items::Outcome;
use crate::items::changes_files;
use crate::items::chunk_text;
use crate::items::has_diff;
use crate::items::merge_call;
use crate::items::tool_item;
use azel_antigravity::protocol::ContentBlock;
use azel_antigravity::protocol::PlanEntry;
use azel_antigravity::protocol::ToolCall;
use codex_app_server_protocol::AgentMessageDeltaNotification;
use codex_app_server_protocol::ItemCompletedNotification;
use codex_app_server_protocol::ItemStartedNotification;
use codex_app_server_protocol::ReasoningTextDeltaNotification;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ThreadItem;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::TurnModelActivity;
use codex_app_server_protocol::TurnModelActivityNotification;
use codex_app_server_protocol::TurnPlanStep;
use codex_app_server_protocol::TurnPlanStepStatus;
use codex_app_server_protocol::TurnPlanUpdatedNotification;

/// What streamed text is shown as.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum TextKind {
    Message,
    Thought,
}

/// The message or thought being streamed.
pub(super) struct OpenText {
    item_id: String,
    kind: TextKind,
    text: String,
}

impl Translator {
    /// Adds a chunk to the message or thought being streamed, starting a new
    /// one when the kind changes. `step` is the ACP step the chunk belongs to.
    pub(super) fn text_chunk(
        &mut self,
        kind: TextKind,
        content: &ContentBlock,
        step: Option<&str>,
    ) -> Vec<ServerNotification> {
        self.ensure_replay_turn();
        let Some(turn) = self.turn.as_mut() else {
            return Vec::new();
        };
        if let Some(step) = step
            && self.fork_points.get(&turn.id).map(String::as_str) != Some(step)
        {
            self.fork_points.insert(turn.id.clone(), step.to_string());
        }
        let delta = chunk_text(content);
        let continues = turn.open.as_ref().is_some_and(|open| open.kind == kind);
        let mut events = Vec::new();
        // New output proves the model no longer waits for its tools.
        if !delta.is_empty() && !turn.foreground_tools.is_empty() {
            turn.foreground_tools.clear();
            events.extend(self.activity(TurnModelActivity::Generating));
        }
        if !continues {
            events.extend(self.close_text());
            let Some(turn) = self.turn.as_mut() else {
                return events;
            };
            let item_id = format!("{}:i{}", turn.id, turn.items.len());
            turn.open = Some(OpenText {
                item_id: item_id.clone(),
                kind,
                text: String::new(),
            });
            let item = text_item(item_id, kind, String::new());
            turn.items.push(started(item.clone()));
            events.extend(self.item_started(item));
        }
        let Some(turn) = self.turn.as_mut() else {
            return events;
        };
        let Some(open) = turn.open.as_mut() else {
            return events;
        };
        open.text.push_str(&delta);
        let thread_id = self.thread_id.clone();
        let (turn_id, item_id) = (turn.id.clone(), open.item_id.clone());
        events.push(match kind {
            TextKind::Thought => {
                ServerNotification::ReasoningTextDelta(ReasoningTextDeltaNotification {
                    thread_id,
                    turn_id,
                    item_id,
                    delta,
                    content_index: 0,
                })
            }
            TextKind::Message => {
                ServerNotification::AgentMessageDelta(AgentMessageDeltaNotification {
                    thread_id,
                    turn_id,
                    item_id,
                    delta,
                })
            }
        });
        events
    }

    /// Completes the message or thought being streamed, if any.
    pub(super) fn close_text(&mut self) -> Option<ServerNotification> {
        let open = self.turn.as_mut()?.open.take()?;
        self.item_completed(text_item(open.item_id, open.kind, open.text))
    }

    /// Applies the first or a later report of a tool call to its card.
    pub(super) fn tool_update(&mut self, update: ToolCall) -> Vec<ServerNotification> {
        self.ensure_replay_turn();
        let mut events = Vec::from_iter(self.close_text());
        let Some(turn) = self.turn.as_mut() else {
            return events;
        };
        let previous_activity = turn.model_activity();
        let id = update.tool_call_id.clone();
        let new_call = !turn.tools.contains_key(&id);
        let (call, shown) = turn
            .tools
            .entry(id.clone())
            .and_modify(|(call, _)| merge_call(call, update.clone()))
            .or_insert_with(|| (update, false));
        let outcome = Outcome::of(call, turn.declined.contains(&id));
        if outcome != Outcome::Running {
            turn.foreground_tools.remove(&id);
        } else if new_call {
            turn.foreground_tools.insert(id.clone());
        }
        // A file change's card waits for its diff, unless it never gets one.
        let ready = !changes_files(call) || has_diff(call) || outcome != Outcome::Running;
        let item = tool_item(call, &self.cwd, outcome);
        let start = ready && !*shown;
        *shown |= ready;
        if start {
            turn.items.push(started(item.clone()));
        } else if let Some(existing) = turn.items.iter_mut().find(|existing| existing.id() == id) {
            existing.payload = item.clone();
        }
        let activity = turn.model_activity();
        if activity != previous_activity {
            events.extend(self.activity(activity));
        }
        if start {
            events.extend(self.item_started(item.clone()));
        }
        if outcome != Outcome::Running {
            events.extend(self.item_completed(item));
        }
        events
    }

    pub(super) fn plan(&mut self, entries: &[PlanEntry]) -> Option<ServerNotification> {
        self.ensure_replay_turn();
        let turn = self.turn.as_ref()?;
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
        Some(ServerNotification::TurnPlanUpdated(
            TurnPlanUpdatedNotification {
                thread_id: self.thread_id.clone(),
                turn_id: turn.id.clone(),
                explanation: None,
                plan,
            },
        ))
    }

    pub(super) fn activity(&self, activity: TurnModelActivity) -> Option<ServerNotification> {
        Some(ServerNotification::TurnModelActivity(
            TurnModelActivityNotification {
                thread_id: self.thread_id.clone(),
                turn_id: self.turn.as_ref()?.id.clone(),
                activity,
            },
        ))
    }

    pub(super) fn item_started(&self, payload: ThreadItemPayload) -> Option<ServerNotification> {
        let turn = self.turn.as_ref()?;
        let now = now_ms();
        Some(ServerNotification::ItemStarted(ItemStartedNotification {
            item: ThreadItem {
                payload,
                started_at_ms: Some(now),
                completed_at_ms: None,
            },
            thread_id: self.thread_id.clone(),
            turn_id: turn.id.clone(),
            started_at_ms: now,
        }))
    }

    /// Reports an item as completed and records its final form.
    pub(super) fn item_completed(
        &mut self,
        payload: ThreadItemPayload,
    ) -> Option<ServerNotification> {
        let now = now_ms();
        let turn = self.turn.as_mut()?;
        if let Some(existing) = turn
            .items
            .iter_mut()
            .find(|existing| existing.id() == payload.id())
        {
            existing.payload = payload.clone();
            existing.completed_at_ms = Some(now);
        }
        Some(ServerNotification::ItemCompleted(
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
        ))
    }
}

impl ActiveTurn {
    /// What the model does, judging by the foreground tools still running.
    fn model_activity(&self) -> TurnModelActivity {
        if self.foreground_tools.is_empty() {
            TurnModelActivity::Generating
        } else {
            TurnModelActivity::WaitingForTool
        }
    }
}

fn text_item(id: String, kind: TextKind, text: String) -> ThreadItemPayload {
    match kind {
        TextKind::Thought => ThreadItemPayload::Reasoning {
            id,
            summary: Vec::new(),
            content: if text.is_empty() {
                Vec::new()
            } else {
                vec![text]
            },
        },
        TextKind::Message => ThreadItemPayload::AgentMessage {
            moderation: None,
            id,
            text,
            phase: None,
            memory_citation: None,
            delivery: None,
            questions: None,
        },
    }
}

fn started(payload: ThreadItemPayload) -> ThreadItem {
    ThreadItem {
        payload,
        started_at_ms: Some(now_ms()),
        completed_at_ms: None,
    }
}

pub(super) fn finished(payload: ThreadItemPayload) -> ThreadItem {
    let now = now_ms();
    ThreadItem {
        payload,
        started_at_ms: Some(now),
        completed_at_ms: Some(now),
    }
}
