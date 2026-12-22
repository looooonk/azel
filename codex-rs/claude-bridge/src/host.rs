//! The entry point the TUI uses to run Claude Code sessions.

use crate::HostEvent;
use crate::Workspace;
use crate::live::LiveSession;
use crate::live::Origin;
use crate::live::ThreadSettings;
use crate::live::lock;
use crate::threads::LocalStore;
use crate::threads::SessionChoices;
use azel_claude_code::ClaudeCodeController;
use azel_claude_code::ClaudeCodeError;
use azel_claude_code::ClaudeHome;
use azel_claude_code::protocol::AgentInfo;
use azel_claude_code::protocol::InitializeResponse;
use azel_claude_code::protocol::ModelInfo;
use azel_claude_code::protocol::PermissionMode;
use azel_claude_code::protocol::SlashCommand;
use codex_app_server_protocol::QueuedSubmission;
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
use tokio::sync::mpsc;
use tokio::task::JoinHandle;

mod agents;
mod histories;
mod lifecycle;
mod sessions;
mod summary_index;
mod titles;
mod turns;
mod warmup;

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
    #[error("the turn was cancelled before it started")]
    Cancelled,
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
    agent_tools: Option<String>,
    inner: Arc<Inner>,
}

#[cfg(test)]
#[path = "host/test_support.rs"]
mod test_support;

struct Inner {
    home: Option<ClaudeHome>,
    /// Where `claude` is, when it is not searched for.
    claude_path: Option<PathBuf>,
    warmup: warmup::Warmup,
    store: Mutex<LocalStore>,
    sessions: Mutex<HashMap<String, Arc<LiveSession>>>,
    /// Processes of closed sessions that may still be exiting.
    exiting: Mutex<Vec<JoinHandle<()>>>,
    summaries: summary_index::SummaryIndex,
    /// The turns of the stored transcripts read lately.
    histories: histories::Histories,
    /// Subagents found in stored sessions, by their thread ID.
    stored_agents: Mutex<HashMap<String, StoredAgentRef>>,
    events: mpsc::UnboundedSender<HostEvent>,
}

/// Where a host finds Claude Code. Tests point it at stand-ins.
struct Setup {
    home: Option<ClaudeHome>,
    claude_path: Option<PathBuf>,
    timing: warmup::Timing,
}

impl ClaudeHost {
    /// Creates a host that keeps Azel's display data under `azel_home`.
    pub fn new(azel_home: &Path) -> (Self, mpsc::UnboundedReceiver<HostEvent>) {
        let setup = Setup {
            home: ClaudeHome::locate(),
            claude_path: None,
            timing: warmup::Timing::default(),
        };
        Self::with_setup(azel_home, setup)
    }

    fn with_setup(azel_home: &Path, setup: Setup) -> (Self, mpsc::UnboundedReceiver<HostEvent>) {
        let (events, receiver) = mpsc::unbounded_channel();
        let inner = Inner {
            home: setup.home,
            claude_path: setup.claude_path,
            warmup: warmup::Warmup::new(setup.timing),
            store: Mutex::new(LocalStore::load(azel_home.join("claude-sessions.json"))),
            sessions: Mutex::new(HashMap::new()),
            exiting: Mutex::new(Vec::new()),
            summaries: summary_index::SummaryIndex::default(),
            histories: histories::Histories::default(),
            stored_agents: Mutex::new(HashMap::new()),
            events,
        };
        (
            Self {
                inner: Arc::new(inner),
                agent_tools: None,
            },
            receiver,
        )
    }

    /// Configure a dedicated desktop agent host. An empty config disables native delegation only.
    #[must_use]
    pub fn with_agent_tools(mut self, config: String) -> Self {
        self.agent_tools = Some(config);
        self
    }

    /// The catalog value that selects a model ID, preferring a short alias
    /// such as `opus` over the full ID. `default` names the model Claude Code
    /// picks for it.
    pub fn catalog_value(&self, model: &str) -> String {
        let catalog = self.cached_catalog();
        let models = catalog
            .as_ref()
            .map(|catalog| catalog.models.as_slice())
            .unwrap_or_default();
        let model = models
            .iter()
            .find(|info| info.value == "default" && model == "default")
            .and_then(|info| info.resolved_model.as_deref())
            .unwrap_or(model);
        models
            .iter()
            .filter(|info| info.value != "default")
            .find(|info| info.value == model || info.resolved_model.as_deref() == Some(model))
            .map_or_else(|| model.to_string(), |info| info.value.clone())
    }

    /// The settings new sessions start with: the last ones the user chose,
    /// in this window or another.
    pub fn default_settings(&self) -> ThreadSettings {
        let mut store = lock(&self.inner.store);
        store.refresh();
        store.defaults().clone()
    }

    pub(crate) fn save_default_settings(
        &self,
        settings: ThreadSettings,
    ) -> Result<(), BridgeError> {
        lock(&self.inner.store).merge_defaults(settings)?;
        Ok(())
    }

    /// Saves a chat's permission mode for its next launch.
    pub(crate) fn save_session_permission(
        &self,
        thread_id: &str,
        mode: Option<PermissionMode>,
    ) -> Result<(), BridgeError> {
        let stored = self.live(thread_id).ok().filter(|live| live.persisted);
        if let (Some(live), Some(mode)) = (stored, mode) {
            let mut unsaved = lock(&live.unsaved);
            match unsaved.as_mut() {
                // Saved with the rest once the session has run a turn.
                Some(choices) => choices.permission_mode = Some(mode),
                None => lock(&self.inner.store)
                    .update_session(thread_id, |choices| choices.permission_mode = Some(mode))?,
            }
        }
        Ok(())
    }

    /// The directories besides its working directory that a session may work
    /// in, whether or not the session is open.
    pub fn additional_dirs(&self, thread_id: &str) -> Vec<AbsolutePathBuf> {
        match self.live(thread_id) {
            Ok(live) => live.additional_dirs.clone(),
            Err(_) => absolute_dirs(lock(&self.inner.store).session(thread_id).additional_dirs),
        }
    }

    /// The settings an open session's next turn runs with.
    pub fn thread_settings(&self, thread_id: &str) -> Option<ThreadSettings> {
        let live = lock(&self.inner.sessions).get(thread_id).cloned()?;
        let settings = lock(&live.desired).clone();
        Some(settings)
    }

    /// The permission mode an open session runs in, or for one that is not
    /// open, the mode the user last chose in it.
    pub fn permission_mode(&self, thread_id: &str) -> Option<PermissionMode> {
        if let Some(settings) = self.thread_settings(thread_id) {
            return settings.permission_mode;
        }
        let mut store = lock(&self.inner.store);
        store.refresh();
        store.session(thread_id).permission_mode
    }

    /// Whether a thread ID names a Claude Code session.
    pub fn owns(&self, thread_id: &str) -> bool {
        lock(&self.inner.sessions).contains_key(thread_id)
            || self.subagent(thread_id).is_some()
            || lock(&self.inner.stored_agents).contains_key(thread_id)
            || self.released_subagent_owner(thread_id).is_some()
            || self.transcript(thread_id).is_some()
    }

    /// The open session that ran a subagent whose turns are no longer kept
    /// in memory.
    fn released_subagent_owner(&self, thread_id: &str) -> Option<String> {
        let sessions = lock(&self.inner.sessions);
        sessions
            .values()
            .find(|live| lock(&live.shared).translator.released_subagent(thread_id))
            .map(|live| live.id.clone())
    }

    pub(crate) fn live(&self, thread_id: &str) -> Result<Arc<LiveSession>, BridgeError> {
        lock(&self.inner.sessions)
            .get(thread_id)
            .cloned()
            .ok_or_else(|| BridgeError::UnknownSession(thread_id.to_string()))
    }

    /// A controller for a session's process, which is started if needed.
    pub(crate) async fn controller(
        &self,
        live: &LiveSession,
    ) -> Result<ClaudeCodeController, BridgeError> {
        let binary = self.binary().await?;
        live.controller(binary, self.agent_tools.as_deref(), || {
            self.transcript(&live.id).is_some()
        })
        .await
    }

    /// Where Claude Code stored a session, if it has.
    fn transcript(&self, thread_id: &str) -> Option<PathBuf> {
        let home = self.inner.home.as_ref()?;
        home.transcript_path(thread_id).ok().flatten()
    }

    /// Whether Claude Code wrote a transcript that a later launch can reopen.
    pub fn has_saved_session(&self, thread_id: &str) -> bool {
        self.transcript(thread_id).is_some()
    }

    /// A handle on a stored session, working where the user set it up to
    /// and in the permission mode they last chose in it.
    fn stored_session(
        &self,
        thread_id: &str,
        cwd: AbsolutePathBuf,
        settings: ThreadSettings,
    ) -> LiveSession {
        let choices = {
            let mut store = lock(&self.inner.store);
            store.refresh();
            store.session(thread_id)
        };
        LiveSession::new(
            thread_id.to_string(),
            Workspace::new(cwd).with_additional_dirs(absolute_dirs(choices.additional_dirs)),
            Origin::Stored,
            ThreadSettings {
                permission_mode: choices.permission_mode,
                ..settings
            },
            self.inner.events.clone(),
        )
    }

    fn register(&self, live: LiveSession) -> Arc<LiveSession> {
        let live = Arc::new(live);
        lock(&self.inner.sessions).insert(live.id.clone(), live.clone());
        self.warn_if_untested();
        live
    }

    /// Stores what a session should remember, now that it has run a turn.
    pub(crate) fn save_choices(&self, live: &LiveSession) {
        let Some(choices) = lock(&live.unsaved).take() else {
            return;
        };
        if choices == SessionChoices::default() {
            return;
        }
        let saved = lock(&self.inner.store).update_session(&live.id, |session| *session = choices);
        if let Err(error) = saved {
            tracing::warn!("could not save a Claude session's settings: {error}");
        }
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

/// The absolute paths among `dirs`, which is all of them unless the store
/// was edited by hand.
fn absolute_dirs(dirs: Vec<PathBuf>) -> Vec<AbsolutePathBuf> {
    dirs.into_iter()
        .filter_map(|dir| AbsolutePathBuf::try_from(dir).ok())
        .collect()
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
        client_turn_id: None,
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
