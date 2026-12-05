//! Subagent threads and background tasks of open Claude Code sessions.

use super::BridgeError;
use super::ClaudeHost;
use super::ClaudeThread;
use super::StoredAgentRef;
use crate::live::lock;
use azel_claude_code::protocol::ClaudeRequest;
use codex_app_server_protocol::ThreadStatus;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::collections::HashMap;

impl ClaudeHost {
    /// A session's background tasks, running ones first.
    pub fn background_tasks(&self, thread_id: &str) -> Vec<crate::BackgroundTask> {
        let live = lock(&self.inner.sessions).get(thread_id).cloned();
        live.map(|live| lock(&live.shared).translator.background_tasks())
            .unwrap_or_default()
    }

    /// A number that changes whenever a session's background tasks do, so a
    /// caller that polls can skip [`ClaudeHost::background_tasks`] while it
    /// stays the same. It is 0 for a session that is not open.
    pub fn background_tasks_revision(&self, thread_id: &str) -> u64 {
        let live = lock(&self.inner.sessions).get(thread_id).cloned();
        live.map_or(0, |live| {
            lock(&live.shared).translator.background_tasks_revision()
        })
    }

    /// Stops a session's running background tasks. Returns how many it stopped.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code rejects a stop request.
    pub async fn stop_background_tasks(&self, thread_id: &str) -> Result<usize, BridgeError> {
        let running: Vec<_> = self
            .background_tasks(thread_id)
            .into_iter()
            .filter(|task| task.status == crate::TaskStatus::Running)
            .collect();
        let Some(controller) = self.live(thread_id)?.running_controller() else {
            return Ok(0);
        };
        for task in &running {
            controller
                .request(ClaudeRequest::StopTask {
                    task_id: task.task_id.clone(),
                })
                .await?;
        }
        Ok(running.len())
    }

    /// The subagent threads of an open session, with their history.
    pub async fn subagent_threads(&self, thread_id: &str) -> Vec<ClaudeThread> {
        let mut threads: Vec<ClaudeThread> = match self.live(thread_id) {
            Ok(live) => {
                let records = lock(&live.shared).translator.subagent_records();
                records
                    .into_iter()
                    .map(|record| subagent_thread(record, live.cwd.clone()))
                    .collect()
            }
            Err(_) => Vec::new(),
        };
        let stored: Vec<String> = lock(&self.inner.stored_agents)
            .iter()
            .filter(|(id, agent)| {
                agent.session_id == thread_id
                    && !threads.iter().any(|known| &known.thread.id == *id)
            })
            .map(|(id, _)| id.clone())
            .collect();
        for id in stored {
            match self.stored_agent_thread(&id).await {
                Some(Ok(thread)) => threads.push(thread),
                Some(Err(error)) => tracing::debug!("could not read a stored subagent: {error}"),
                None => {}
            }
        }
        threads
    }

    /// Reads a stored subagent's transcript.
    pub(super) async fn stored_agent_thread(
        &self,
        thread_id: &str,
    ) -> Option<Result<ClaudeThread, BridgeError>> {
        let stored = lock(&self.inner.stored_agents).get(thread_id).cloned()?;
        let transcript = stored
            .session_transcript
            .with_extension("")
            .join("subagents")
            .join(format!("agent-{}.jsonl", stored.agent.agent_id));
        let cwd = stored.cwd.clone();
        let host = self.clone();
        let read =
            tokio::task::spawn_blocking(move || host.inner.histories.subagent(&transcript, &cwd))
                .await
                .map_err(|error| std::io::Error::other(error.to_string()));
        let history = match read {
            Ok(Ok(history)) => history,
            Ok(Err(error)) | Err(error) => return Some(Err(error.into())),
        };
        let created_at = history
            .turns
            .first()
            .and_then(|turn| turn.started_at)
            .unwrap_or_default();
        let mut thread = crate::threads::new_thread(thread_id, stored.cwd, created_at);
        thread.parent_thread_id = Some(stored.session_id);
        thread.model = history.model.or(stored.agent.model);
        thread.can_accept_direct_input = Some(false);
        thread.agent_nickname = Some(stored.agent.kind.clone());
        thread.agent_role = Some(stored.agent.kind);
        thread.preview = stored.agent.name;
        thread.status = ThreadStatus::Idle;
        Some(Ok(ClaudeThread {
            thread,
            turns: history.turns,
        }))
    }

    /// Remembers the subagents a stored session started so their threads open.
    pub(crate) fn register_stored_agents(
        &self,
        session_id: &str,
        session_transcript: &std::path::Path,
        cwd: &AbsolutePathBuf,
        agents: Vec<crate::history::StoredAgent>,
    ) {
        let mut stored = lock(&self.inner.stored_agents);
        for agent in agents {
            stored.insert(
                agent.thread_id.clone(),
                StoredAgentRef {
                    session_id: session_id.to_string(),
                    session_transcript: session_transcript.to_path_buf(),
                    cwd: cwd.clone(),
                    agent,
                },
            );
        }
    }

    /// The thread IDs of an open session's live subagents.
    pub(crate) fn live_agent_ids(&self, thread_id: &str) -> HashMap<String, String> {
        self.live(thread_id)
            .map(|live| lock(&live.shared).translator.subagent_ids())
            .unwrap_or_default()
    }

    /// Reads a stored subagent thread when the ID names one.
    pub(crate) async fn read_stored_agent(
        &self,
        thread_id: &str,
    ) -> Option<Result<ClaudeThread, BridgeError>> {
        self.stored_agent_thread(thread_id).await
    }

    /// A subagent thread of any open session, with that session's directory.
    pub(super) fn subagent(
        &self,
        thread_id: &str,
    ) -> Option<(crate::translate::SubagentRecord, AbsolutePathBuf)> {
        let sessions = lock(&self.inner.sessions);
        sessions.values().find_map(|live| {
            let record = lock(&live.shared).translator.subagent_record(thread_id)?;
            Some((record, live.cwd.clone()))
        })
    }
}

/// The thread record of a subagent.
pub(crate) fn subagent_thread(
    record: crate::translate::SubagentRecord,
    cwd: AbsolutePathBuf,
) -> ClaudeThread {
    let created_at = record
        .turns
        .first()
        .and_then(|turn| turn.started_at)
        .unwrap_or_else(|| crate::translate::now_ms() / 1000);
    let mut thread = crate::threads::new_thread(&record.thread_id, cwd, created_at);
    thread.parent_thread_id = Some(record.parent_thread_id);
    thread.model = record.model;
    thread.can_accept_direct_input = Some(false);
    thread.agent_nickname = Some(record.name);
    thread.agent_role = Some(record.kind);
    thread.status = match record.turns.last().map(|turn| turn.status.clone()) {
        Some(codex_app_server_protocol::TurnStatus::InProgress) => ThreadStatus::Active {
            active_flags: Vec::new(),
        },
        _ => ThreadStatus::Idle,
    };
    thread.preview = record.path;
    ClaudeThread {
        thread,
        turns: record.turns,
    }
}
