//! Claude Code subagents as Codex agent threads.
//!
//! Each `Agent` call starts a subagent whose messages Claude Code streams with
//! the call's ID as `parent_tool_use_id`. Azel gives every subagent a thread
//! of its own: the parent shows a spawn item, the subagent's work arrives as
//! turns and items on its thread, and its history is kept so the agent view
//! can open it later.

use super::Translation;
use super::Translator;
use crate::items::AgentCall;
use crate::items::ToolCall;
use crate::items::agent_call_item;
use azel_claude_code::protocol::OutputMessage;
use azel_claude_code::protocol::ResultMessage;
use azel_claude_code::protocol::Usage;
use codex_app_server_protocol::CollabAgentStatus;
use codex_app_server_protocol::CollabAgentTool;
use codex_app_server_protocol::CollabAgentToolCallStatus;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::SubAgentActivityKind;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::Turn;
use codex_app_server_protocol::TurnItemsView;
use codex_app_server_protocol::TurnStatus;
use codex_app_server_protocol::UserInput;
use serde_json::Value;
use std::collections::HashMap;

/// How many of a session's finished subagents keep their turns in memory. A
/// long session can run hundreds, so older ones are read when they are
/// opened: from the transcript Claude Code stores of every one, or from the
/// session's own archive when Claude Code stores nothing of it.
const MAX_FINISHED_SUBAGENTS: usize = 8;

/// Tools that start a subagent.
pub(crate) fn is_agent_tool(name: &str) -> bool {
    matches!(name, "Agent" | "Task")
}

/// What Azel shows about a subagent thread.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct SubagentRecord {
    pub(crate) thread_id: String,
    pub(crate) parent_thread_id: String,
    /// The agent path, such as `/root/general_purpose_1`.
    pub(crate) path: String,
    pub(crate) name: String,
    pub(crate) kind: String,
    pub(crate) model: Option<String>,
    pub(crate) turns: Vec<Turn>,
}

/// A subagent's own translator plus what its parent needs to know.
pub(super) struct Subagent {
    pub(super) translator: Translator,
    kind: String,
    name: String,
    finished: bool,
}

/// The `parent_tool_use_id` of a subagent's message.
pub(super) fn parent_of(message: &OutputMessage) -> Option<&str> {
    match message {
        OutputMessage::StreamEvent(event) => event.parent_tool_use_id.as_deref(),
        OutputMessage::Assistant(assistant) => assistant.parent_tool_use_id.as_deref(),
        OutputMessage::User(user) => user.parent_tool_use_id.as_deref(),
        _ => None,
    }
}

impl Translator {
    /// Routes a subagent's message to the translator that owns it.
    pub(super) fn translate_for_subagent(
        &mut self,
        scope: &str,
        message: &OutputMessage,
    ) -> Translation {
        let Some(subagent) = self.subagent_mut(scope) else {
            return Translation::default();
        };
        let translator = &mut subagent.translator;
        let translation = translator.translate(message);
        translator.record(&translation.events);
        if translation
            .events
            .iter()
            .any(|event| matches!(event, ServerNotification::TurnCompleted(_)))
        {
            self.trim_finished_subagents();
        }
        translation
    }

    /// Starts a subagent for an `Agent` call.
    pub(super) fn spawn_subagent(&mut self, call: &ToolCall) -> Vec<ServerNotification> {
        let input = &call.input;
        let field = |key: &str| {
            input
                .get(key)
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_string()
        };
        let kind = Some(field("subagent_type"))
            .filter(|kind| !kind.is_empty())
            .unwrap_or_else(|| "agent".to_string());
        self.spawned += 1;
        let name = format!("{}_{}", agent_name(&kind), self.spawned);
        let path = format!("{}/{name}", self.path);
        let thread_id = uuid::Uuid::new_v4().to_string();
        let mut translator = Translator::new(thread_id.clone(), self.cwd.clone());
        translator.scope = Some(call.id.clone());
        translator.path = path.clone();
        translator.history = Some(Vec::new());

        let prompt = field("prompt");
        let model = Some(field("model"))
            .filter(|model| !model.is_empty())
            .or_else(|| self.model.clone());
        translator.model = model.clone();
        let mut events = self.item_started(agent_call_item(
            call,
            AgentCall {
                tool: CollabAgentTool::SpawnAgent,
                sender: &self.thread_id,
                receiver: &thread_id,
                status: CollabAgentToolCallStatus::InProgress,
                agent_status: CollabAgentStatus::Running,
                message: None,
                model: model.clone(),
            },
        ));
        let activity = ThreadItemPayload::SubAgentActivity {
            model,
            reasoning_effort: None,
            id: format!("{}:started", call.id),
            kind: SubAgentActivityKind::Started,
            agent_thread_id: thread_id,
            agent_path: path,
        };
        events.extend(self.item_started(activity.clone()));
        events.extend(self.item_completed(activity));

        let mut opened = translator.open_turn(format!("{}:turn", call.id));
        let task = ThreadItemPayload::UserMessage {
            id: format!("{}:prompt", call.id),
            client_id: None,
            content: vec![UserInput::Text {
                text: prompt,
                text_elements: Vec::new(),
            }],
        };
        opened.extend(translator.item_started(task.clone()));
        opened.extend(translator.item_completed(task));
        translator.record(&opened);
        events.extend(opened);
        self.subagents.insert(
            call.id.clone(),
            Subagent {
                translator,
                kind,
                name,
                finished: false,
            },
        );
        events
    }

    /// The parent's item once the `Agent` call returns. A subagent started in
    /// the background keeps running after its call returns.
    pub(super) fn complete_agent_call(
        &mut self,
        call: &ToolCall,
        is_error: bool,
        structured: Option<&Value>,
        summary: String,
    ) -> Vec<ServerNotification> {
        let done = structured
            .and_then(|result| result.get("status"))
            .and_then(Value::as_str)
            .is_some_and(|status| matches!(status, "completed" | "failed" | "error"));
        let parent = self.thread_id.clone();
        let resolved = structured
            .and_then(|result| result.get("resolvedModel"))
            .and_then(Value::as_str)
            .map(str::to_string);
        let (mut events, thread_id) = match self.subagents.get_mut(&call.id) {
            Some(subagent) => {
                if let Some(model) = &resolved {
                    subagent.translator.model = Some(model.clone());
                }
                let thread_id = subagent.translator.thread_id.clone();
                let finished = if done || is_error {
                    let status = if is_error {
                        TurnStatus::Failed
                    } else {
                        TurnStatus::Completed
                    };
                    finish(subagent, &parent, status, Some(&summary))
                } else {
                    Vec::new()
                };
                (finished, thread_id)
            }
            None => (Vec::new(), String::new()),
        };
        let (call_status, agent_status) = match (is_error, done) {
            (true, _) => (
                CollabAgentToolCallStatus::Failed,
                CollabAgentStatus::Errored,
            ),
            (false, true) => (
                CollabAgentToolCallStatus::Completed,
                CollabAgentStatus::Completed,
            ),
            (false, false) => (
                CollabAgentToolCallStatus::Completed,
                CollabAgentStatus::Running,
            ),
        };
        let message = (!summary.is_empty()).then_some(summary);
        events.extend(self.item_completed(agent_call_item(
            call,
            AgentCall {
                tool: CollabAgentTool::SpawnAgent,
                sender: &self.thread_id,
                receiver: &thread_id,
                status: call_status,
                agent_status,
                message,
                model: resolved,
            },
        )));
        self.release_old_subagents(&call.id);
        events
    }

    /// Finishes a background subagent when Claude Code reports its task ended.
    pub(super) fn task_notification(&mut self, raw: &Value) -> Vec<ServerNotification> {
        let Some(tool_use_id) = raw.get("tool_use_id").and_then(Value::as_str) else {
            return Vec::new();
        };
        let status = match raw.get("status").and_then(Value::as_str) {
            Some("completed") => TurnStatus::Completed,
            Some("failed" | "error") => TurnStatus::Failed,
            _ => TurnStatus::Interrupted,
        };
        let summary = raw.get("summary").and_then(Value::as_str);
        let events = match self.subagent_parent_mut(tool_use_id) {
            Some((parent, subagent)) => finish(subagent, &parent, status, summary),
            None => Vec::new(),
        };
        self.release_old_subagents(tool_use_id);
        events
    }

    /// Notes that one of the session's subagents finished and stops keeping
    /// the turns of those that finished longest ago. A released subagent's
    /// thread ID stays known, so its turns open as the same thread.
    fn release_old_subagents(&mut self, finished_call: &str) {
        // A subagent's session decides what to keep of the agents below it.
        if self.scope.is_some() {
            return;
        }
        let newly_finished = self
            .subagents
            .get(finished_call)
            .is_some_and(|subagent| subagent.finished)
            && !self
                .finished_subagents
                .iter()
                .any(|call| call == finished_call);
        if newly_finished {
            self.finished_subagents.push_back(finished_call.to_string());
        }
        self.trim_finished_subagents();
    }

    fn trim_finished_subagents(&mut self) {
        // Some parents finish before their own background agents. Keep those
        // trees alive, without letting them block eviction of settled siblings.
        for _ in 0..self.finished_subagents.len() {
            if self.finished_subagents.len() <= MAX_FINISHED_SUBAGENTS {
                break;
            }
            let Some(oldest) = self.finished_subagents.pop_front() else {
                return;
            };
            let Some(subagent) = self.subagents.remove(&oldest) else {
                continue;
            };
            if !subagent.translator.settled() {
                // Its own subagents still report to it; keep it for now.
                self.subagents.insert(oldest.clone(), subagent);
                self.finished_subagents.push_back(oldest);
                continue;
            }
            // A session that keeps its own turns has no transcript to read
            // the tree back from, so its turns move to the session's archive.
            if self.history.is_some() {
                let mut tree = vec![subagent.record(&self.thread_id)];
                tree.extend(subagent.translator.subagent_records());
                if let Err(error) = self.archived_subagents.store(tree) {
                    // Nothing else holds these turns. Keep them in memory and
                    // try again when the next subagent finishes.
                    tracing::warn!("could not move a finished subagent out of memory: {error}");
                    self.subagents.insert(oldest.clone(), subagent);
                    self.finished_subagents.push_front(oldest);
                    return;
                }
            }
            self.released_subagents
                .extend(subagent.translator.subagent_ids());
            self.released_subagents
                .insert(oldest, subagent.translator.thread_id);
        }
    }

    /// Whether every subagent below this translator has finished.
    pub(super) fn settled(&self) -> bool {
        self.subagents
            .values()
            .all(|subagent| subagent.finished && subagent.translator.settled())
    }

    /// Whether a thread is a finished subagent whose turns are no longer
    /// kept in memory.
    pub(crate) fn released_subagent(&self, thread_id: &str) -> bool {
        self.released_subagents
            .values()
            .any(|released| released == thread_id)
    }

    /// A subagent anywhere below this translator and its parent's thread ID.
    fn subagent_parent_mut(&mut self, scope: &str) -> Option<(String, &mut Subagent)> {
        if self.subagents.contains_key(scope) {
            let parent = self.thread_id.clone();
            return self
                .subagents
                .get_mut(scope)
                .map(|subagent| (parent, subagent));
        }
        self.subagents
            .values_mut()
            .find_map(|subagent| subagent.translator.subagent_parent_mut(scope))
    }

    /// A subagent anywhere below this translator, by the ID of its `Agent` call.
    fn subagent_mut(&mut self, scope: &str) -> Option<&mut Subagent> {
        if self.subagents.contains_key(scope) {
            return self.subagents.get_mut(scope);
        }
        self.subagents
            .values_mut()
            .find_map(|subagent| subagent.translator.subagent_mut(scope))
    }

    /// The record of a subagent thread anywhere below this translator. One
    /// that was archived is read back, which reads that subagent alone.
    pub(crate) fn subagent_record(&self, thread_id: &str) -> Option<SubagentRecord> {
        self.subagents
            .values()
            .find_map(|subagent| {
                if subagent.translator.thread_id == thread_id {
                    return Some(subagent.record(&self.thread_id));
                }
                subagent.translator.subagent_record(thread_id)
            })
            .or_else(|| self.archived_subagents.load(thread_id))
    }

    /// The thread ID of every subagent below this translator, by the ID of
    /// the `Agent` call that started it, including those no longer kept.
    pub(crate) fn subagent_ids(&self) -> HashMap<String, String> {
        let mut ids = self.released_subagents.clone();
        for (call_id, subagent) in &self.subagents {
            ids.insert(call_id.clone(), subagent.translator.thread_id.clone());
            ids.extend(subagent.translator.subagent_ids());
        }
        ids
    }

    /// Every subagent thread below this translator, parents before children.
    ///
    /// An archived subagent is listed from memory, with only the agent
    /// messages of its turns; [`Translator::subagent_record`] reads the rest.
    pub(crate) fn subagent_records(&self) -> Vec<SubagentRecord> {
        let mut records = Vec::new();
        for subagent in self.subagents.values() {
            records.push(subagent.record(&self.thread_id));
            records.extend(subagent.translator.subagent_records());
        }
        records.extend(self.archived_subagents.outlines().cloned());
        records
    }

    /// Keeps the thread's own finished items and turns, when it keeps history.
    pub(crate) fn record(&mut self, events: &[ServerNotification]) {
        let Some(history) = self.history.as_mut() else {
            return;
        };
        for event in events {
            match event {
                ServerNotification::TurnStarted(started) if started.thread_id == self.thread_id => {
                    history.push(Turn {
                        items_view: TurnItemsView::Full,
                        ..started.turn.clone()
                    });
                }
                ServerNotification::ItemCompleted(completed)
                    if completed.thread_id == self.thread_id =>
                {
                    if let Some(turn) = history
                        .iter_mut()
                        .rev()
                        .find(|turn| turn.id == completed.turn_id)
                    {
                        turn.items.push(completed.item.clone());
                    }
                }
                ServerNotification::TurnCompleted(done) if done.thread_id == self.thread_id => {
                    if let Some(turn) = history
                        .iter_mut()
                        .rev()
                        .find(|turn| turn.id == done.turn.id)
                    {
                        let items = std::mem::take(&mut turn.items);
                        *turn = Turn {
                            items,
                            items_view: TurnItemsView::Full,
                            ..done.turn.clone()
                        };
                    }
                }
                _ => {}
            }
        }
    }
}

impl Subagent {
    fn record(&self, parent_thread_id: &str) -> SubagentRecord {
        SubagentRecord {
            thread_id: self.translator.thread_id.clone(),
            parent_thread_id: parent_thread_id.to_string(),
            path: self.translator.path.clone(),
            name: self.name.clone(),
            kind: self.kind.clone(),
            model: self.translator.model.clone(),
            turns: self.translator.history.clone().unwrap_or_default(),
        }
    }
}

/// Ends a subagent's turn, once. Its final report is recorded as a message
/// to its parent, which is how the agent communications view shows it.
fn finish(
    subagent: &mut Subagent,
    parent_thread_id: &str,
    status: TurnStatus,
    summary: Option<&str>,
) -> Vec<ServerNotification> {
    if subagent.finished {
        return Vec::new();
    }
    subagent.finished = true;
    let translator = &mut subagent.translator;
    let mut events = Vec::new();
    if let Some(report) = summary.filter(|report| !report.trim().is_empty()) {
        let call = ToolCall {
            id: format!("{}:report", translator.scope.clone().unwrap_or_default()),
            name: "Agent".to_string(),
            input: serde_json::json!({ "prompt": report }),
        };
        let item = agent_call_item(
            &call,
            AgentCall {
                tool: CollabAgentTool::SendMessage,
                sender: &translator.thread_id,
                receiver: parent_thread_id,
                status: CollabAgentToolCallStatus::Completed,
                agent_status: CollabAgentStatus::Completed,
                message: None,
                model: None,
            },
        );
        events.extend(translator.item_started(item.clone()));
        events.extend(translator.item_completed(item));
    }
    let result = ResultMessage {
        subtype: match status {
            TurnStatus::Completed => "success",
            TurnStatus::Interrupted => "interrupted",
            TurnStatus::Failed | TurnStatus::InProgress => "error_during_execution",
        }
        .to_string(),
        is_error: status == TurnStatus::Failed,
        session_id: translator.thread_id.clone(),
        result: summary.map(str::to_string),
        num_turns: 0,
        duration_ms: 0,
        total_cost_usd: None,
        stop_reason: None,
        usage: Usage::default(),
        permission_denials: Vec::new(),
        model_usage: Value::Null,
    };
    events.extend(translator.finish_turn(&result));
    translator.record(&events);
    events
}

/// An agent-path segment: lowercase letters, digits, and underscores.
pub(crate) fn agent_name(kind: &str) -> String {
    let name: String = kind
        .chars()
        .map(|ch| match ch {
            'a'..='z' | '0'..='9' => ch,
            'A'..='Z' => ch.to_ascii_lowercase(),
            _ => '_',
        })
        .collect();
    let name = name.trim_matches('_');
    if name.is_empty() || name == "root" {
        "agent".to_string()
    } else {
        name.to_string()
    }
}
