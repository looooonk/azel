//! The Antigravity sessions Azel runs: one official `agy acp` process per
//! working directory and tool permission policy, and the
//! translation state of each conversation Azel has open.
//!
//! Antigravity owns its conversations, sign-in, quota, agent loop, and tool
//! decisions. Azel keeps only what it shows and what the user chose, in its
//! own store, and re-applies those choices whenever a conversation is
//! reopened, because Antigravity resets a reopened session's settings. It
//! reads the quota with `agy usage`, since ACP reports none.

use crate::AntigravitySettings;
use crate::HostEvent;
use crate::approvals::Prompt;
use crate::catalog::AntigravityCatalog;
use crate::store::Store;
use crate::translate::Translator;
use azel_antigravity::AcpClient;
use azel_antigravity::AntigravityBinary;
use azel_antigravity::AntigravityError;
use azel_antigravity::ToolPermissions;
use azel_antigravity::protocol::AvailableCommand;
use azel_antigravity::protocol::ConfigOption;
use azel_antigravity::protocol::MODE_OPTION;
use azel_antigravity::protocol::MODEL_OPTION;
use azel_antigravity::protocol::SessionInfo;
use azel_antigravity::protocol::THOUGHT_LEVEL_OPTION;
use azel_antigravity::protocol::config_option;
use codex_app_server_protocol::ServerNotification;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::collections::HashMap;
use std::path::Path;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::MutexGuard;
use tokio::sync::mpsc;

mod pool;
mod quota;
mod sessions;
mod settings;
mod turns;

#[cfg(test)]
mod test_support;

pub use sessions::ListFilter;
pub use turns::QueueOutcome;

/// The name of Azel's store file for Antigravity conversations.
const STORE_FILE: &str = "antigravity-sessions.json";

/// Why an Antigravity request failed, in words for the user.
#[derive(Debug, thiserror::Error)]
pub enum BridgeError {
    #[error(transparent)]
    Antigravity(#[from] AntigravityError),
    #[error("Antigravity has no conversation {0}")]
    UnknownSession(String),
    #[error("No Antigravity permission request {0} is waiting")]
    UnknownPrompt(String),
    #[error("Antigravity is still working on this conversation")]
    Busy,
    #[error("{0}")]
    Unsupported(String),
    #[error("Azel could not read or write a file: {0}")]
    Io(#[from] std::io::Error),
    #[error("The answer does not match Antigravity's request: {0}")]
    Answer(#[from] serde_json::Error),
}

/// Starts an ACP connection for a working directory.
#[cfg(test)]
pub(crate) type Connect = Arc<
    dyn Fn(
            PathBuf,
            ToolPermissions,
            azel_antigravity::Handler,
        ) -> std::pin::Pin<
            Box<dyn std::future::Future<Output = Result<AcpClient, AntigravityError>> + Send>,
        > + Send
        + Sync,
>;

/// Reads the account's quota in place of `agy usage`.
#[cfg(test)]
pub(crate) type ReadQuota =
    Arc<dyn Fn() -> Result<azel_antigravity::QuotaReport, AntigravityError> + Send + Sync>;

/// Runs Antigravity conversations for one Azel process. Cheap to clone.
#[derive(Clone)]
pub struct AntigravityHost {
    inner: Arc<Inner>,
}

struct Inner {
    agent_server: Option<serde_json::Value>,
    events: mpsc::UnboundedSender<HostEvent>,
    store: Mutex<Store>,
    state: Mutex<State>,
    /// One permit, so conversations open one at a time and none is opened
    /// twice. Opening holds it across Antigravity's answers.
    attach: tokio::sync::Semaphore,
    launcher: Launcher,
    catalog: Mutex<Option<AntigravityCatalog>>,
    quota: Mutex<quota::Quota>,
}

enum Launcher {
    Installed(tokio::sync::OnceCell<AntigravityBinary>),
    #[cfg(test)]
    Test {
        connect: Connect,
        quota: ReadQuota,
    },
}

#[derive(Default)]
struct State {
    /// The launch flag applies to all sessions in the process.
    clients: HashMap<(PathBuf, ToolPermissions), Pooled>,
    sessions: HashMap<String, Session>,
    /// Permission requests waiting for the user, by Azel's request ID.
    prompts: HashMap<String, Prompt>,
    next_request: u64,
    next_generation: u64,
    /// Conversations Antigravity listed, by ID.
    listed: HashMap<String, SessionInfo>,
    /// Slash commands from the latest session that listed them.
    commands: Vec<AvailableCommand>,
}

#[derive(Clone)]
struct Pooled {
    client: Arc<AcpClient>,
    generation: u64,
}

/// A conversation Azel has open.
struct Session {
    permissions: ToolPermissions,
    additional_dirs: Vec<PathBuf>,
    translator: Translator,
    /// The process generation the session is open in, if any.
    attached: Option<u64>,
    /// The session's settings as Antigravity last reported them.
    options: Vec<ConfigOption>,
}

impl AntigravityHost {
    /// Creates a host that keeps Azel's records under `azel_home`. Returns
    /// the host and the receiver of everything its sessions report.
    pub fn new(azel_home: &Path) -> (Self, mpsc::UnboundedReceiver<HostEvent>) {
        let store = Store::load(azel_home.join(STORE_FILE));
        Self::with_launcher(store, Launcher::Installed(tokio::sync::OnceCell::new()))
    }

    /// Create a host dedicated to one desktop agent and its private tool channel.
    pub fn with_agent_server(
        azel_home: &Path,
        server: serde_json::Value,
    ) -> (Self, mpsc::UnboundedReceiver<HostEvent>) {
        let store = Store::load(azel_home.join(STORE_FILE));
        Self::create(
            store,
            Launcher::Installed(tokio::sync::OnceCell::new()),
            Some(server),
        )
    }

    fn with_launcher(
        store: Store,
        launcher: Launcher,
    ) -> (Self, mpsc::UnboundedReceiver<HostEvent>) {
        Self::create(store, launcher, None)
    }

    fn create(
        store: Store,
        launcher: Launcher,
        agent_server: Option<serde_json::Value>,
    ) -> (Self, mpsc::UnboundedReceiver<HostEvent>) {
        let (events, receiver) = mpsc::unbounded_channel();
        let inner = Inner {
            agent_server,
            events,
            store: Mutex::new(store),
            state: Mutex::default(),
            attach: tokio::sync::Semaphore::new(1),
            launcher,
            catalog: Mutex::new(None),
            quota: Mutex::default(),
        };
        (
            Self {
                inner: Arc::new(inner),
            },
            receiver,
        )
    }

    /// Finds the installed `agy`, once.
    ///
    /// # Errors
    ///
    /// Fails when `agy` is missing, cannot run, or has no ACP server.
    pub async fn binary(&self) -> Result<AntigravityBinary, BridgeError> {
        match &self.inner.launcher {
            Launcher::Installed(binary) => {
                let binary = binary
                    .get_or_try_init(|| async {
                        let binary = AntigravityBinary::locate().await?;
                        if binary.is_newer_than_tested() {
                            tracing::info!(
                                "agy {} is newer than the {} Azel was tested with",
                                binary.version(),
                                azel_antigravity::TESTED_VERSION
                            );
                        }
                        Ok::<_, AntigravityError>(binary)
                    })
                    .await?;
                Ok(binary.clone())
            }
            #[cfg(test)]
            Launcher::Test { .. } => Err(BridgeError::Unsupported(
                "test hosts have no agy".to_string(),
            )),
        }
    }

    /// The installed `agy` release, once known.
    pub fn version(&self) -> String {
        match &self.inner.launcher {
            Launcher::Installed(binary) => binary
                .get()
                .map(|binary| binary.version().to_string())
                .unwrap_or_default(),
            #[cfg(test)]
            Launcher::Test { .. } => "test".to_string(),
        }
    }

    /// What the installed Antigravity offered when last asked.
    pub fn cached_catalog(&self) -> Option<AntigravityCatalog> {
        let mut catalog = lock(&self.inner.catalog).clone()?;
        catalog.commands = lock(&self.inner.state).commands.clone();
        Some(catalog)
    }

    /// The settings new conversations start with: the user's last choices.
    pub fn default_settings(&self) -> AntigravitySettings {
        let mut store = lock(&self.inner.store);
        store.refresh();
        store.defaults()
    }

    /// A conversation's settings: as Antigravity accepted them while it is
    /// open, otherwise as the user last chose them.
    pub fn thread_settings(&self, thread_id: &str) -> Option<AntigravitySettings> {
        if let Some(session) = lock(&self.inner.state).sessions.get(thread_id)
            && !session.options.is_empty()
        {
            let mut settings = settings_of(&session.options);
            if session.permissions == ToolPermissions::FullAccess {
                settings.mode = Some(AntigravitySettings::FULL_ACCESS.to_string());
            }
            return Some(settings);
        }
        lock(&self.inner.store).settings(thread_id)
    }

    /// Directories besides its working directory that a conversation may use.
    pub fn additional_dirs(&self, thread_id: &str) -> Vec<AbsolutePathBuf> {
        let open = lock(&self.inner.state)
            .sessions
            .get(thread_id)
            .map(|session| session.additional_dirs.clone());
        let dirs = open.unwrap_or_else(|| {
            lock(&self.inner.store)
                .session(thread_id)
                .map(|record| record.additional_dirs.clone())
                .unwrap_or_default()
        });
        dirs.into_iter()
            .filter_map(|dir| AbsolutePathBuf::try_from(dir).ok())
            .collect()
    }

    /// Whether a thread is an Antigravity conversation Azel knows of.
    pub fn owns(&self, thread_id: &str) -> bool {
        {
            let state = lock(&self.inner.state);
            if state.sessions.contains_key(thread_id) || state.listed.contains_key(thread_id) {
                return true;
            }
        }
        let mut store = lock(&self.inner.store);
        store.refresh();
        store.session(thread_id).is_some()
    }

    fn emit(&self, events: impl IntoIterator<Item = ServerNotification>) {
        for event in events {
            let _ = self
                .inner
                .events
                .send(HostEvent::Notification(Box::new(event)));
        }
    }
}

/// The model, thinking level, and mode in a session's settings.
pub(crate) fn settings_of(options: &[ConfigOption]) -> AntigravitySettings {
    let current = |id: &str| {
        config_option(options, id)
            .and_then(ConfigOption::current)
            .map(str::to_string)
    };
    AntigravitySettings {
        model: current(MODEL_OPTION),
        thought_level: current(THOUGHT_LEVEL_OPTION),
        mode: current(MODE_OPTION),
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}
