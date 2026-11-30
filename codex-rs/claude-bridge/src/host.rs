//! The entry point the TUI uses to run Claude Code sessions.

use crate::HostEvent;
use crate::approvals;
use crate::history::turns_from_transcript;
use crate::live::LiveSession;
use crate::live::Origin;
use crate::live::ThreadSettings;
use crate::live::lock;
use crate::threads;
use crate::threads::LocalStore;
use crate::translate::PendingTurn;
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
use azel_claude_code::protocol::PermissionDecision;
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
use codex_app_server_protocol::UserInput;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::collections::HashMap;
use std::path::Path;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::Mutex;
use std::time::SystemTime;
use tokio::sync::OnceCell;
use tokio::sync::mpsc;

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

/// What happened to a message the user queued.
#[derive(Debug, Clone)]
pub enum QueueOutcome {
    Queued(QueuedSubmission),
    Started(Turn),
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
            || self
                .inner
                .home
                .as_ref()
                .and_then(|home| home.transcript_path(thread_id).ok().flatten())
                .is_some()
    }

    /// Lists stored sessions, newest first.
    ///
    /// # Errors
    ///
    /// Fails when the Claude Code session store cannot be read.
    pub async fn list_threads(
        &self,
        archived: bool,
        search: Option<String>,
        fallback_cwd: AbsolutePathBuf,
    ) -> Result<Vec<Thread>, BridgeError> {
        let host = self.clone();
        let stored = tokio::task::spawn_blocking(move || host.stored_sessions())
            .await
            .map_err(|error| std::io::Error::other(error.to_string()))??;
        let store = lock(&self.inner.store).clone();
        let sessions = lock(&self.inner.sessions).clone();
        let mut threads: Vec<Thread> = stored
            .iter()
            .filter(|session| session.first_prompt.is_some() || session.custom_title.is_some())
            .filter(|session| store.is_archived(&session.id) == archived)
            .map(|session| {
                let mut thread = threads::stored_thread(session, &store, &fallback_cwd);
                if let Some(live) = sessions.get(&session.id) {
                    thread.status = live_status(live);
                }
                thread
            })
            .filter(|thread| {
                search
                    .as_deref()
                    .is_none_or(|term| threads::matches_search(thread, term))
            })
            .collect();
        threads.sort_by(|a, b| {
            b.recency_at
                .cmp(&a.recency_at)
                .then_with(|| a.id.cmp(&b.id))
        });
        Ok(threads)
    }

    /// Opens a new session in `cwd`.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code is unavailable.
    pub async fn start_thread(
        &self,
        cwd: AbsolutePathBuf,
        settings: ThreadSettings,
    ) -> Result<ClaudeThread, BridgeError> {
        self.binary().await?;
        let spare = {
            let mut spare = self.inner.spare.lock().await;
            match spare.as_ref() {
                Some((_, spare_cwd, _)) if spare_cwd == &cwd => spare.take(),
                _ => None,
            }
        };
        let id = spare
            .as_ref()
            .map_or_else(|| uuid::Uuid::new_v4().to_string(), |(id, _, _)| id.clone());
        let live = self.register(LiveSession::new(
            id.clone(),
            cwd.clone(),
            Origin::New,
            settings,
            self.inner.events.clone(),
        ));
        match spare {
            Some((_, _, session)) => live.adopt(session, ThreadSettings::default()).await,
            None => {
                // Launch now so the first turn does not wait for Claude Code.
                let host = self.clone();
                let warming = live.clone();
                tokio::spawn(async move {
                    if let Ok(binary) = host.binary().await
                        && let Err(error) = warming.controller(binary).await
                    {
                        tracing::warn!("could not start Claude Code: {error}");
                    }
                });
            }
        }
        let mut thread = threads::new_thread(&id, cwd, crate::translate::now_ms() / 1000);
        thread.status = ThreadStatus::Idle;
        Ok(ClaudeThread {
            thread,
            turns: Vec::new(),
        })
    }

    /// Opens a stored session and reads its history.
    ///
    /// # Errors
    ///
    /// Fails when the session does not exist or cannot be read.
    pub async fn resume_thread(
        &self,
        thread_id: &str,
        settings: ThreadSettings,
        fallback_cwd: AbsolutePathBuf,
    ) -> Result<ClaudeThread, BridgeError> {
        let mut opened = self.read_thread(thread_id, fallback_cwd).await?;
        let live = lock(&self.inner.sessions).get(thread_id).cloned();
        if opened.thread.status == ThreadStatus::NotLoaded {
            opened.thread.status = ThreadStatus::Idle;
        }
        if live.is_none() {
            // Continue with the model the session last used.
            let model = opened
                .thread
                .model
                .as_deref()
                .map(|model| self.catalog_value(model));
            let settings = ThreadSettings {
                model: model.or(settings.model),
                ..settings
            };
            self.register(LiveSession::new(
                thread_id.to_string(),
                opened.thread.cwd.clone(),
                Origin::Stored,
                settings,
                self.inner.events.clone(),
            ));
        }
        Ok(opened)
    }

    /// Copies a session into a new one that continues from the same history.
    ///
    /// # Errors
    ///
    /// Fails when the session does not exist or cannot be read.
    pub async fn fork_thread(
        &self,
        thread_id: &str,
        settings: ThreadSettings,
        fallback_cwd: AbsolutePathBuf,
    ) -> Result<ClaudeThread, BridgeError> {
        let parent = self.read_thread(thread_id, fallback_cwd).await?;
        let id = uuid::Uuid::new_v4().to_string();
        let cwd = parent.thread.cwd.clone();
        self.register(LiveSession::new(
            id.clone(),
            cwd.clone(),
            Origin::ForkOf(thread_id.to_string()),
            settings,
            self.inner.events.clone(),
        ));
        let mut thread = threads::new_thread(&id, cwd, crate::translate::now_ms() / 1000);
        thread.forked_from_id = Some(thread_id.to_string());
        thread.status = ThreadStatus::Idle;
        thread.name = parent
            .thread
            .name
            .clone()
            .map(|name| format!("{name} (fork)"));
        thread.preview = parent.thread.preview.clone();
        Ok(ClaudeThread {
            thread,
            turns: parent.turns,
        })
    }

    /// Reads a session and its history without opening it.
    ///
    /// # Errors
    ///
    /// Fails when the session does not exist or cannot be read.
    pub async fn read_thread(
        &self,
        thread_id: &str,
        fallback_cwd: AbsolutePathBuf,
    ) -> Result<ClaudeThread, BridgeError> {
        let live = lock(&self.inner.sessions).get(thread_id).cloned();
        let transcript = self
            .inner
            .home
            .as_ref()
            .and_then(|home| home.transcript_path(thread_id).ok().flatten());
        let Some(transcript) = transcript else {
            // A new session has no transcript until its first turn.
            let live = live.ok_or_else(|| BridgeError::UnknownSession(thread_id.to_string()))?;
            let mut thread = threads::new_thread(
                thread_id,
                live.cwd.clone(),
                crate::translate::now_ms() / 1000,
            );
            thread.status = live_status(&live);
            return Ok(ClaudeThread {
                thread,
                turns: Vec::new(),
            });
        };
        let (session, records) = tokio::task::spawn_blocking(move || {
            Ok::<_, std::io::Error>((
                StoredSession::read(transcript.clone())?,
                azel_claude_code::read_transcript(&transcript)?,
            ))
        })
        .await
        .map_err(|error| std::io::Error::other(error.to_string()))??;
        let store = lock(&self.inner.store).clone();
        let mut thread = threads::stored_thread(&session, &store, &fallback_cwd);
        if let Some(live) = &live {
            thread.status = live_status(live);
        }
        thread.model = records.iter().rev().find_map(|record| {
            let message = record.get("message").filter(|_| {
                record.get("type").and_then(serde_json::Value::as_str) == Some("assistant")
            })?;
            let model = message.get("model").and_then(serde_json::Value::as_str)?;
            // Synthetic replies, such as local command output, name no real model.
            (!model.starts_with('<')).then(|| model.to_string())
        });
        let turns = turns_from_transcript(&records, &thread.cwd);
        Ok(ClaudeThread { thread, turns })
    }

    /// Starts a user turn, or queues it behind the running turn.
    ///
    /// # Errors
    ///
    /// Fails when the session is unknown or Claude Code cannot start.
    pub async fn start_turn(
        &self,
        thread_id: &str,
        input: Vec<UserInput>,
        client_id: String,
        settings: ThreadSettings,
    ) -> Result<Turn, BridgeError> {
        let live = self.live(thread_id)?;
        {
            let mut desired = lock(&live.desired);
            *desired = merge_settings(desired.clone(), settings);
        }
        let pending = PendingTurn {
            id: uuid::Uuid::new_v4().to_string(),
            input,
            client_id,
        };
        let controller = live.controller(self.binary().await?).await?;
        live.apply_settings(&controller).await?;
        let started = lock(&live.shared).translator.begin_turn(&pending);
        let Some(events) = started else {
            let events = lock(&live.shared).translator.enqueue(pending.clone());
            live.emit(events);
            return Ok(pending_turn(&pending.id));
        };
        live.emit(events);
        LiveSession::send_input(&controller, &pending.input).await?;
        Ok(pending_turn(&pending.id))
    }

    /// Adds a message to the running turn, or starts a turn when none runs.
    ///
    /// # Errors
    ///
    /// Fails when the session is unknown or Claude Code cannot be reached.
    pub async fn steer(
        &self,
        thread_id: &str,
        input: Vec<UserInput>,
        client_id: String,
    ) -> Result<String, BridgeError> {
        let live = self.live(thread_id)?;
        let steered = lock(&live.shared)
            .translator
            .steer(input.clone(), client_id.clone());
        match (steered, live.running_controller().await) {
            (Some((turn_id, events)), Some(controller)) => {
                live.emit(events);
                LiveSession::send_input(&controller, &input).await?;
                Ok(turn_id)
            }
            _ => Ok(self
                .start_turn(thread_id, input, client_id, ThreadSettings::default())
                .await?
                .id),
        }
    }

    /// Stops the running turn.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code rejects the interrupt.
    pub async fn interrupt(&self, thread_id: &str) -> Result<(), BridgeError> {
        let live = self.live(thread_id)?;
        lock(&live.shared).translator.mark_interrupted();
        if let Some(controller) = live.running_controller().await {
            controller.interrupt().await?;
        }
        Ok(())
    }

    /// Answers a Claude Code prompt the TUI showed.
    ///
    /// # Errors
    ///
    /// Fails when the prompt is no longer waiting or the answer does not fit it.
    pub async fn resolve(
        &self,
        request_id: &RequestId,
        result: serde_json::Value,
    ) -> Result<(), BridgeError> {
        let (live, prompt) = self.take_prompt(request_id)?;
        let answer = approvals::answer(&prompt, result)?;
        let controller = live
            .running_controller()
            .await
            .ok_or(BridgeError::UnknownPrompt)?;
        controller
            .respond_to_permission(prompt.claude_request_id, answer.decision)
            .await?;
        if let Some(mode) = answer.permission_mode {
            lock(&live.desired).permission_mode = Some(mode.clone());
            controller.set_permission_mode(mode).await?;
        }
        Ok(())
    }

    /// Declines a Claude Code prompt without an answer.
    ///
    /// # Errors
    ///
    /// Fails when the prompt is no longer waiting.
    pub async fn reject(&self, request_id: &RequestId, message: String) -> Result<(), BridgeError> {
        let (live, prompt) = self.take_prompt(request_id)?;
        let controller = live
            .running_controller()
            .await
            .ok_or(BridgeError::UnknownPrompt)?;
        let decision = PermissionDecision::Deny {
            message,
            interrupt: false,
        };
        controller
            .respond_to_permission(prompt.claude_request_id, decision)
            .await?;
        Ok(())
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

    /// Renames a session through Claude Code.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code cannot be started or rejects the title.
    pub async fn rename(&self, thread_id: &str, title: String) -> Result<(), BridgeError> {
        let live = self.live_or_resume(thread_id)?;
        let controller = live.controller(self.binary().await?).await?;
        controller
            .request(ClaudeRequest::RenameSession { title })
            .await?;
        Ok(())
    }

    /// Archives or restores a session in Azel's own store.
    ///
    /// # Errors
    ///
    /// Fails when Azel's store cannot be written.
    pub fn set_archived(&self, thread_id: &str, archived: bool) -> Result<(), BridgeError> {
        lock(&self.inner.store).set_archived(thread_id, archived)?;
        Ok(())
    }

    /// Moves a session into a project, or out of every project.
    ///
    /// # Errors
    ///
    /// Fails when Azel's store cannot be written.
    pub fn set_project(
        &self,
        thread_id: &str,
        project_id: Option<String>,
    ) -> Result<(), BridgeError> {
        lock(&self.inner.store).set_project(thread_id, project_id)?;
        Ok(())
    }

    /// Deletes a session's transcript after stopping its process.
    ///
    /// # Errors
    ///
    /// Fails when the transcript cannot be removed.
    pub async fn delete(&self, thread_id: &str) -> Result<(), BridgeError> {
        let live = lock(&self.inner.sessions).remove(thread_id);
        if let Some(live) = live {
            live.stop().await;
        }
        if let Some(transcript) = self
            .inner
            .home
            .as_ref()
            .and_then(|home| home.transcript_path(thread_id).ok().flatten())
        {
            threads::delete_transcript(&transcript)?;
        }
        lock(&self.inner.store).forget(thread_id)?;
        Ok(())
    }

    /// Compacts a session's context with Claude Code's `/compact`.
    ///
    /// # Errors
    ///
    /// Fails while a turn runs or when Claude Code cannot be reached.
    pub async fn compact(&self, thread_id: &str) -> Result<(), BridgeError> {
        let live = self.live(thread_id)?;
        let controller = live.controller(self.binary().await?).await?;
        let events = lock(&live.shared)
            .translator
            .begin_command_turn(uuid::Uuid::new_v4().to_string())
            .ok_or(BridgeError::Busy)?;
        live.emit(events);
        controller.send_text("/compact").await?;
        Ok(())
    }

    /// Sends a Claude Code control request to a session's process.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code cannot be reached or rejects the request.
    pub async fn control(
        &self,
        thread_id: &str,
        request: ClaudeRequest,
    ) -> Result<serde_json::Value, BridgeError> {
        let live = self.live_or_resume(thread_id)?;
        let controller = live.controller(self.binary().await?).await?;
        Ok(controller.request(request).await?)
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
        if let Some((_, _, session)) = self.inner.spare.lock().await.take()
            && let Err(error) = session.shutdown().await
        {
            tracing::debug!("spare Claude Code process did not exit cleanly: {error}");
        }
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
        let sessions: Vec<_> = lock(&self.inner.sessions).values().cloned().collect();
        sessions
            .into_iter()
            .find_map(|live| {
                let prompt = lock(&live.shared).prompts.remove(id)?;
                Some((live, prompt))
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
