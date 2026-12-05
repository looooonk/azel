//! The subagents a stored session started, and the thread IDs they open under.

use crate::items::AgentCall;
use crate::items::Progress;
use crate::items::ToolCall;
use crate::items::agent_call_item;
use codex_app_server_protocol::CollabAgentStatus;
use codex_app_server_protocol::CollabAgentTool;
use codex_app_server_protocol::CollabAgentToolCallStatus;
use codex_app_server_protocol::ThreadItemPayload;
use serde_json::Value;
use std::collections::HashMap;

/// The thread IDs of the subagents a session started.
#[derive(Debug, Clone, PartialEq, Eq)]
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
    pub(crate) model: Option<String>,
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

    /// The item for an `Agent` call, and the stored subagent its result names.
    pub(super) fn call_item(
        &self,
        call: &ToolCall,
        progress: Progress<'_>,
    ) -> (ThreadItemPayload, Option<StoredAgent>) {
        let structured = match progress {
            Progress::Finished(outcome) => outcome.structured,
            Progress::Running => None,
        };
        let receiver = self.thread_for(&call.id, structured).unwrap_or_default();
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
        let field = |key: &str| {
            call.input
                .get(key)
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_string()
        };
        let model = structured
            .and_then(|result| result.get("resolvedModel"))
            .or_else(|| call.input.get("model"))
            .and_then(Value::as_str)
            .map(str::to_string);
        let found = structured
            .and_then(|result| result.get("agentId"))
            .and_then(Value::as_str)
            .filter(|_| !receiver.is_empty())
            .map(|agent_id| StoredAgent {
                thread_id: receiver.clone(),
                agent_id: agent_id.to_string(),
                kind: Some(field("subagent_type"))
                    .filter(|kind| !kind.is_empty())
                    .unwrap_or_else(|| "agent".to_string()),
                name: field("description"),
                model: model.clone(),
            });
        let item = agent_call_item(
            call,
            AgentCall {
                tool: CollabAgentTool::SpawnAgent,
                sender: &self.session_id,
                receiver: &receiver,
                status,
                agent_status,
                message,
                model,
            },
        );
        (item, found)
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
