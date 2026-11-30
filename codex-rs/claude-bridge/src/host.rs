//! The entry point the TUI uses to run Claude Code sessions.

use crate::HostEvent;
use crate::approvals;
use crate::live::LiveSession;
use crate::live::Origin;
use crate::live::ThreadSettings;
use crate::live::lock;
use crate::threads::LocalStore;
use crate::usage;
use azel_claude_code::ClaudeCodeBinary;
use azel_claude_code::ClaudeCodeError;
use azel_claude_code::ClaudeCodeSession;
use azel_claude_code::ClaudeHome;
use azel_claude_code::SessionLaunch;
use azel_claude_code::StoredSession;
use azel_claude_code::protocol::AgentInfo;
use azel_claude_code::protocol::ClaudeRequest;
use azel_claude_code::protocol::InitializeResponse;
use azel_claude_code::protocol::ModelInfo;
use azel_claude_code::protocol::PermissionMode;
use azel_claude_code::protocol::SlashCommand;
use codex_app_server_protocol::QueuedSubmission;
use codex_app_server_protocol::RateLimitSnapshot;
use codex_app_server_protocol::RequestId;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadStatus;
use codex_app_server_protocol::Turn;
use codex_app_server_protocol::TurnItemsView;
use codex_app_server_protocol::TurnStatus;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::collections::HashMap;
use std::path::Path;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::Mutex;
use std::time::SystemTime;
use tokio::sync::OnceCell;
use tokio::sync::mpsc;

mod sessions;
mod turns;

/// Errors from Claude Code sessions, worded for the person using Azel.
#[derive(Debug, thiserror::Error)]
pub enum BridgeError {
    #[error("Claude Code is not available: {0}")]
    Unavailable(String),
    #[error("no Claude Code session {0}")]
    UnknownSession(String),
    #[error("this Claude Code prompt is no longer waiting for an answer")]
    UnknownPrompt,
    #[error("wait for the current turn to finish first")]
    Busy,
    #[error(transparent)]
    ClaudeCode(#[from] ClaudeCodeError),
    #[error("could not read Claude Code sessions: {0}")]
    Io(#[from] std::io::Error),
    #[error("unexpected answer to a Claude Code prompt: {0}")]
    Answer(#[from] serde_json::Error),
}

/// Models, commands, and agents Claude Code offers.
#[derive(Debug, Clone, PartialEq)]
pub struct ClaudeCatalog {
    pub version: Option<String>,
    pub models: Vec<ModelInfo>,
    pub commands: Vec<SlashCommand>,
    pub agents: Vec<AgentInfo>,
    pub permission_mode: Option<PermissionMode>,
}

impl From<&InitializeResponse> for ClaudeCatalog {
    fn from(response: &InitializeResponse) -> Self {
        Self {
            version: response.claude_code_version.clone(),
            models: response.models.clone(),
            commands: response.commands.clone(),
            agents: response.agents.clone(),
            permission_mode: response.current_permission_mode.clone(),
        }
    }
}

/// A Claude Code session opened in Azel, with its history.
#[derive(Debug, Clone)]
pub struct ClaudeThread {
    pub thread: Thread,
    pub turns: Vec<Turn>,
}

/// Where a stored subagent's transcript is.
#[derive(Debug, Clone)]
struct StoredAgentRef {
    session_id: String,
    /// The session's transcript, beside which its subagents' transcripts live.
    session_transcript: PathBuf,
    cwd: AbsolutePathBuf,
    agent: crate::history::StoredAgent,
}

/// What happened to a message the user queued.
#[derive(Debug, Clone)]
pub enum QueueOutcome {
    Queued(QueuedSubmission),
    Started(Box<Turn>),
}

/// Runs Claude Code sessions for the TUI.
///
/// Cloning is cheap; clones share sessions. Events from every session arrive
/// on the receiver returned by [`ClaudeHost::new`].
#[derive(Clone)]
pub struct ClaudeHost {
    inner: Arc<Inner>,
}

struct Inner {
    home: Option<ClaudeHome>,
    binary: OnceCell<Result<ClaudeCodeBinary, String>>,
    store: Mutex<LocalStore>,
    sessions: Mutex<HashMap<String, Arc<LiveSession>>>,
    summaries: Mutex<HashMap<PathBuf, (SystemTime, StoredSession)>>,
    /// Subagents found in stored sessions, by their thread ID.
    stored_agents: Mutex<HashMap<String, StoredAgentRef>>,
    events: mpsc::UnboundedSender<HostEvent>,
    catalog: Mutex<Option<ClaudeCatalog>>,
    rate_limits: Mutex<Option<RateLimitSnapshot>>,
    /// A started process with no transcript, handed to the next new session.
    spare: tokio::sync::Mutex<Option<(String, AbsolutePathBuf, ClaudeCodeSession)>>,
}

impl ClaudeHost {
    /// Creates a host that keeps Azel's display data under `azel_home`.
    pub fn new(azel_home: &Path) -> (Self, mpsc::UnboundedReceiver<HostEvent>) {
        let (events, receiver) = mpsc::unbounded_channel();
        let inner = Inner {
            home: ClaudeHome::locate(),
            binary: OnceCell::new(),
            store: Mutex::new(LocalStore::load(azel_home.join("claude-sessions.json"))),
            sessions: Mutex::new(HashMap::new()),
            summaries: Mutex::new(HashMap::new()),
            stored_agents: Mutex::new(HashMap::new()),
            events,
            catalog: Mutex::new(None),
            rate_limits: Mutex::new(None),
            spare: tokio::sync::Mutex::new(None),
        };
        (
            Self {
                inner: Arc::new(inner),
            },
            receiver,
        )
    }

    /// Finds the `claude` binary, once.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code is not installed or too old.
    pub async fn binary(&self) -> Result<&ClaudeCodeBinary, BridgeError> {
        let located = self
            .inner
            .binary
            .get_or_init(|| async {
                let binary = ClaudeCodeBinary::locate()
                    .await
                    .map_err(|error| error.to_string())?;
                if let azel_claude_code::Compatibility::TooOld { minimum } = binary.compatibility()
                {
                    return Err(format!(
                        "Claude Code {} is older than the supported {minimum}",
                        binary.version()
                    ));
                }
                Ok(binary)
            })
            .await;
        located
            .as_ref()
            .map_err(|error| BridgeError::Unavailable(error.clone()))
    }

    /// Starts a spare process in `cwd` to learn the catalog and limits ahead of
    /// the first Claude Code session.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code cannot start.
    pub async fn warm_up(&self, cwd: &AbsolutePathBuf) -> Result<ClaudeCatalog, BridgeError> {
        if let Some(catalog) = self.cached_catalog() {
            return Ok(catalog);
        }
        let binary = self.binary().await?;
        let id = uuid::Uuid::new_v4().to_string();
        let session = ClaudeCodeSession::start(
            binary,
            SessionLaunch::new(cwd.as_path()).with_session_id(&id),
        )
        .await?;
        let catalog = ClaudeCatalog::from(session.initialize_response());
        *lock(&self.inner.catalog) = Some(catalog.clone());
        let controller = session.controller();
        *self.inner.spare.lock().await = Some((id, cwd.clone(), session));
        if let Ok(reply) = controller
            .request(ClaudeRequest::GetUsage {
                skip_behaviors: true,
            })
            .await
        {
            *lock(&self.inner.rate_limits) = usage::usage_snapshot(&reply);
        }
        Ok(catalog)
    }

    pub fn cached_catalog(&self) -> Option<ClaudeCatalog> {
        lock(&self.inner.catalog).clone()
    }

    /// The catalog value that selects a model ID, preferring a short alias
    /// such as `opus` over the full ID.
    pub fn catalog_value(&self, model: &str) -> String {
        let catalog = lock(&self.inner.catalog);
        let models = catalog
            .as_ref()
            .map(|catalog| catalog.models.as_slice())
            .unwrap_or_default();
        models
            .iter()
            .filter(|info| info.value != "default")
            .find(|info| info.value == model || info.resolved_model.as_deref() == Some(model))
            .map_or_else(|| model.to_string(), |info| info.value.clone())
    }

    /// The settings new sessions start with: the last ones the user chose.
    pub fn default_settings(&self) -> ThreadSettings {
        lock(&self.inner.store).defaults().clone()
    }

    pub(crate) fn save_defaults(&self, defaults: ThreadSettings) -> Result<(), BridgeError> {
        lock(&self.inner.store).set_defaults(defaults)?;
        Ok(())
    }

    /// The settings an open session's next turn runs with.
    pub fn thread_settings(&self, thread_id: &str) -> Option<ThreadSettings> {
        let live = lock(&self.inner.sessions).get(thread_id).cloned()?;
        let settings = lock(&live.desired).clone();
        Some(settings)
    }

    /// Whether a thread ID names a Claude Code session.
    pub fn owns(&self, thread_id: &str) -> bool {
        lock(&self.inner.sessions).contains_key(thread_id)
            || self.subagent(thread_id).is_some()
            || lock(&self.inner.stored_agents).contains_key(thread_id)
            || self
                .inner
                .home
                .as_ref()
                .and_then(|home| home.transcript_path(thread_id).ok().flatten())
                .is_some()
    }

    /// The Claude subscription's limits, refreshed from any running session.
    pub async fn rate_limits(&self) -> Option<RateLimitSnapshot> {
        let controller = {
            let sessions: Vec<_> = lock(&self.inner.sessions).values().cloned().collect();
            let mut found = None;
            for live in sessions {
                if let Some(controller) = live.running_controller().await {
                    found = Some(controller);
                    break;
                }
            }
            match found {
                Some(controller) => Some(controller),
                None => self
                    .inner
                    .spare
                    .lock()
                    .await
                    .as_ref()
                    .map(|(_, _, session)| session.controller()),
            }
        };
        if let Some(controller) = controller
            && let Ok(reply) = controller
                .request(ClaudeRequest::GetUsage {
                    skip_behaviors: true,
                })
                .await
            && let Some(snapshot) = usage::usage_snapshot(&reply)
        {
            *lock(&self.inner.rate_limits) = Some(snapshot);
        }
        lock(&self.inner.rate_limits).clone()
    }

    /// Records limits Claude Code reported during a turn.
    pub fn note_rate_limits(&self, snapshot: &RateLimitSnapshot) {
        let mut cached = lock(&self.inner.rate_limits);
        match cached.as_mut() {
            // Events carry windows but not the plan name or credits.
            Some(current) => {
                current.primary = snapshot.primary.clone().or(current.primary.take());
                current.secondary = snapshot.secondary.clone().or(current.secondary.take());
            }
            None => *cached = Some(snapshot.clone()),
        }
    }

    /// Closes a session the TUI no longer shows: its process stops unless a
    /// turn is running, and a later resume starts a new one.
    pub async fn close(&self, thread_id: &str) {
        let live = lock(&self.inner.sessions).get(thread_id).cloned();
        let Some(live) = live else {
            return;
        };
        if lock(&live.shared).translator.is_busy() {
            return;
        }
        lock(&self.inner.sessions).remove(thread_id);
        live.stop().await;
    }

    /// Stops every process Azel started.
    pub async fn shutdown(&self) {
        let sessions: Vec<_> = lock(&self.inner.sessions)
            .drain()
            .map(|(_, live)| live)
            .collect();
        for live in sessions {
            live.stop().await;
        }
        let spare = self.inner.spare.lock().await.take();
        if let Some((_, _, session)) = spare
            && let Err(error) = session.shutdown().await
        {
            tracing::debug!("spare Claude Code process did not exit cleanly: {error}");
        }
    }

    /// A session's background tasks, running ones first.
    pub fn background_tasks(&self, thread_id: &str) -> Vec<crate::BackgroundTask> {
        let live = lock(&self.inner.sessions).get(thread_id).cloned();
        live.map(|live| lock(&live.shared).translator.background_tasks())
            .unwrap_or_default()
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
        let Some(controller) = self.live(thread_id)?.running_controller().await else {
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
    async fn stored_agent_thread(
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
        let read =
            tokio::task::spawn_blocking(move || azel_claude_code::read_transcript(&transcript))
                .await
                .map_err(|error| std::io::Error::other(error.to_string()));
        let records = match read {
            Ok(Ok(records)) => records,
            Ok(Err(error)) | Err(error) => return Some(Err(error.into())),
        };
        let history = crate::history::turns_from_transcript(
            &records,
            &cwd,
            crate::history::Transcript::Subagent,
        );
        let created_at = history
            .turns
            .first()
            .and_then(|turn| turn.started_at)
            .unwrap_or_default();
        let mut thread = crate::threads::new_thread(thread_id, cwd, created_at);
        thread.parent_thread_id = Some(stored.session_id);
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
    fn subagent(
        &self,
        thread_id: &str,
    ) -> Option<(crate::translate::SubagentRecord, AbsolutePathBuf)> {
        let sessions = lock(&self.inner.sessions);
        sessions.values().find_map(|live| {
            let record = lock(&live.shared).translator.subagent_record(thread_id)?;
            Some((record, live.cwd.clone()))
        })
    }

    pub(crate) fn live(&self, thread_id: &str) -> Result<Arc<LiveSession>, BridgeError> {
        lock(&self.inner.sessions)
            .get(thread_id)
            .cloned()
            .ok_or_else(|| BridgeError::UnknownSession(thread_id.to_string()))
    }

    /// The open session, or a resumable handle on a stored one.
    fn live_or_resume(&self, thread_id: &str) -> Result<Arc<LiveSession>, BridgeError> {
        if let Ok(live) = self.live(thread_id) {
            return Ok(live);
        }
        let home = self
            .inner
            .home
            .as_ref()
            .ok_or_else(|| BridgeError::UnknownSession(thread_id.to_string()))?;
        let transcript = home
            .transcript_path(thread_id)?
            .ok_or_else(|| BridgeError::UnknownSession(thread_id.to_string()))?;
        let session = StoredSession::read(transcript)?;
        let cwd = session
            .cwd
            .as_deref()
            .and_then(|cwd| AbsolutePathBuf::try_from(PathBuf::from(cwd)).ok())
            .ok_or_else(|| BridgeError::UnknownSession(thread_id.to_string()))?;
        Ok(self.register(LiveSession::new(
            thread_id.to_string(),
            cwd,
            Origin::Stored,
            ThreadSettings::default(),
            self.inner.events.clone(),
        )))
    }

    fn register(&self, live: LiveSession) -> Arc<LiveSession> {
        let live = Arc::new(live);
        lock(&self.inner.sessions).insert(live.id.clone(), live.clone());
        live
    }

    fn take_prompt(
        &self,
        request_id: &RequestId,
    ) -> Result<(Arc<LiveSession>, approvals::Prompt), BridgeError> {
        let RequestId::String(id) = request_id else {
            return Err(BridgeError::UnknownPrompt);
        };
        let sessions = lock(&self.inner.sessions);
        sessions
            .values()
            .find_map(|live| {
                let prompt = lock(&live.shared).prompts.remove(id)?;
                Some((live.clone(), prompt))
            })
            .ok_or(BridgeError::UnknownPrompt)
    }

    /// Summaries of every stored session, rereading only changed transcripts.
    fn stored_sessions(&self) -> std::io::Result<Vec<StoredSession>> {
        let Some(home) = &self.inner.home else {
            return Ok(Vec::new());
        };
        let transcripts = home.transcripts()?;
        let mut cache = lock(&self.inner.summaries);
        let mut sessions = Vec::with_capacity(transcripts.len());
        for (path, modified) in transcripts {
            match cache.get(&path) {
                Some((cached, session)) if *cached == modified => sessions.push(session.clone()),
                _ => match StoredSession::read(path.clone()) {
                    Ok(session) => {
                        cache.insert(path, (modified, session.clone()));
                        sessions.push(session);
                    }
                    // A transcript can vanish between listing and reading.
                    Err(error) => tracing::debug!("skipping unreadable Claude transcript: {error}"),
                },
            }
        }
        Ok(sessions)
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

fn live_status(live: &LiveSession) -> ThreadStatus {
    if lock(&live.shared).translator.is_busy() {
        ThreadStatus::Active {
            active_flags: Vec::new(),
        }
    } else {
        ThreadStatus::Idle
    }
}

pub(crate) fn merge_settings(current: ThreadSettings, update: ThreadSettings) -> ThreadSettings {
    ThreadSettings {
        model: update.model.or(current.model),
        effort: update.effort.or(current.effort),
        permission_mode: update.permission_mode.or(current.permission_mode),
        fast_mode: update.fast_mode.or(current.fast_mode),
    }
}

pub(crate) fn pending_turn(id: &str) -> Turn {
    Turn {
        id: id.to_string(),
        root_turn_id: None,
        items: Vec::new(),
        items_view: TurnItemsView::NotLoaded,
        status: TurnStatus::InProgress,
        error: None,
        started_at: Some(crate::translate::now_ms() / 1000),
        completed_at: None,
        duration_ms: None,
    }
}
