//! Finding Claude Code and learning what it offers before a session needs it.
//!
//! Azel never keeps a Claude Code process running for a window that only uses
//! Codex. Warming up starts one to read the catalog and the subscription's
//! limits, keeps it briefly in case a session starts right away, and then
//! stops it. Later, limits are refreshed from whichever session is running,
//! or by a short-lived process when none is.

use super::BridgeError;
use super::ClaudeCatalog;
use super::ClaudeHost;
use crate::HostEvent;
use crate::Workspace;
use crate::live::lock;
use crate::usage;
use crate::usage::CLAUDE_LIMIT_ID;
use crate::usage::ClaudeRateLimits;
use azel_claude_code::ClaudeCodeBinary;
use azel_claude_code::ClaudeCodeController;
use azel_claude_code::ClaudeCodeSession;
use azel_claude_code::Compatibility;
use azel_claude_code::SessionLaunch;
use azel_claude_code::protocol::ClaudeRequest;
use codex_app_server_protocol::AccountRateLimitsUpdatedNotification;
use codex_app_server_protocol::RateLimitSnapshot;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::WarningNotification;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::sync::Mutex;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering;
use std::time::Duration;
use std::time::Instant;
use tokio::sync::OnceCell;
use tokio::sync::watch;

/// How long the host waits before it gives up on, repeats, or refreshes
/// something. Tests shorten these.
#[derive(Debug, Clone, Copy)]
pub(super) struct Timing {
    /// How long a warmed-up process waits for a session to adopt it.
    pub(super) spare_grace: Duration,
    /// How long a failed search for Claude Code is repeated instead of
    /// retried, so a burst of requests does not each wait for the same
    /// failure.
    pub(super) retry_delay: Duration,
    /// How old the known limits may be before a process is started to
    /// refresh them, and how often that is attempted at most.
    pub(super) rate_limits_max_age: Duration,
}

impl Default for Timing {
    fn default() -> Self {
        Self {
            spare_grace: Duration::from_secs(30),
            retry_delay: Duration::from_secs(3),
            rate_limits_max_age: Duration::from_secs(300),
        }
    }
}

/// What the host knows about Claude Code ahead of any session.
pub(super) struct Warmup {
    binary: OnceCell<Located>,
    /// The latest failed search for Claude Code.
    failure: Mutex<Option<(Instant, String)>>,
    /// Whether the user was told the installed release is untested.
    warned: AtomicBool,
    catalog: Mutex<Option<ClaudeCatalog>>,
    /// The latest known limits, and when they were read.
    rate_limits: Mutex<Option<(ClaudeRateLimits, Instant)>>,
    spare: Mutex<SpareSlot>,
    spares_started: AtomicU64,
    timing: Timing,
    /// Where the TUI last warmed up, which is where limits are probed.
    cwd: Mutex<Option<AbsolutePathBuf>>,
    /// When a process was last started only to read the limits.
    probed: Mutex<Option<Instant>>,
}

struct Located {
    binary: ClaudeCodeBinary,
    /// What to tell the user about the release, once they open a session.
    warning: Option<String>,
}

/// A started process with no transcript, handed to the next new session.
struct Spare {
    id: String,
    cwd: AbsolutePathBuf,
    session: ClaudeCodeSession,
    /// Tells this spare from a later one when its grace period ends.
    number: u64,
}

/// Where the spare process stands.
enum SpareSlot {
    Empty,
    /// Warming up is starting one; the receiver turns true once that ended,
    /// so a session started meanwhile can wait for it instead of starting a
    /// second process.
    Starting(watch::Receiver<bool>),
    Ready(Box<Spare>),
}

/// Empties the slot again if warming up is abandoned midway, and releases
/// whoever waits for it either way.
struct SpareStart<'a> {
    slot: &'a Mutex<SpareSlot>,
    done: watch::Sender<bool>,
    armed: bool,
}

impl Drop for SpareStart<'_> {
    fn drop(&mut self) {
        if self.armed {
            *lock(self.slot) = SpareSlot::Empty;
        }
        let _ = self.done.send(true);
    }
}

impl Warmup {
    pub(super) fn new(timing: Timing) -> Self {
        Self {
            binary: OnceCell::new(),
            failure: Mutex::new(None),
            warned: AtomicBool::new(false),
            catalog: Mutex::new(None),
            rate_limits: Mutex::new(None),
            spare: Mutex::new(SpareSlot::Empty),
            spares_started: AtomicU64::new(0),
            timing,
            cwd: Mutex::new(None),
            probed: Mutex::new(None),
        }
    }
}

impl ClaudeHost {
    /// Finds the `claude` binary and checks that Azel can drive it. A failed
    /// search is repeated on a later call, so installing or repairing Claude
    /// Code while Azel runs is enough.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code is not installed, is too old, or no longer
    /// offers a command-line flag Azel relies on.
    pub async fn binary(&self) -> Result<&ClaudeCodeBinary, BridgeError> {
        let warmup = &self.inner.warmup;
        let located = warmup
            .binary
            .get_or_try_init(|| async {
                let recent = lock(&warmup.failure)
                    .as_ref()
                    .filter(|(failed, _)| failed.elapsed() < warmup.timing.retry_delay)
                    .map(|(_, message)| message.clone());
                if let Some(message) = recent {
                    return Err(BridgeError::Unavailable(message));
                }
                Self::locate(self.inner.claude_path.as_deref())
                    .await
                    .map_err(|message| {
                        *lock(&warmup.failure) = Some((Instant::now(), message.clone()));
                        BridgeError::Unavailable(message)
                    })
            })
            .await?;
        self.warn_if_untested();
        Ok(&located.binary)
    }

    /// Checks that the installed Claude Code can start a local Azel session.
    ///
    /// # Errors
    ///
    /// Reports a missing executable, unsupported version or missing CLI flag.
    pub async fn check_installation() -> Result<(), BridgeError> {
        Self::locate(None)
            .await
            .map(|_| ())
            .map_err(BridgeError::Unavailable)
    }

    async fn locate(path: Option<&std::path::Path>) -> Result<Located, String> {
        let found = match path {
            Some(path) => ClaudeCodeBinary::at_path(path).await,
            None => ClaudeCodeBinary::locate().await,
        };
        let binary = found.map_err(|error| error.to_string())?;
        let version = binary.version();
        let warning = match binary.compatibility() {
            Compatibility::TooOld { minimum } => {
                return Err(format!(
                    "Claude Code {version} is older than the supported {minimum}"
                ));
            }
            Compatibility::Untested { tested } => Some(format!(
                "Claude Code {version} is newer than {tested}, the newest release Azel has been \
                 tested with. Claude Code sessions may not work as expected."
            )),
            Compatibility::Supported => None,
        };
        let missing = binary
            .missing_flags()
            .await
            .map_err(|error| error.to_string())?;
        if !missing.is_empty() {
            return Err(format!(
                "Claude Code {version} no longer offers {}, which Azel relies on",
                missing.join(", ")
            ));
        }
        Ok(Located { binary, warning })
    }

    /// Tells the user, once, that the installed release is newer than any
    /// Azel was tested with. A window that only uses Codex is never told.
    pub(super) fn warn_if_untested(&self) {
        let warmup = &self.inner.warmup;
        let Some(warning) = warmup
            .binary
            .get()
            .and_then(|located| located.warning.as_ref())
        else {
            return;
        };
        if warmup.warned.load(Ordering::Acquire)
            || lock(&self.inner.sessions).is_empty()
            || warmup.warned.swap(true, Ordering::AcqRel)
        {
            return;
        }
        let _ = self.inner.events.send(HostEvent::Notification(Box::new(
            ServerNotification::Warning(WarningNotification {
                thread_id: None,
                message: warning.clone(),
            }),
        )));
    }

    /// Learns the catalog and limits ahead of the first Claude Code session
    /// by starting a process in `cwd`. The process is kept for a short while,
    /// for a session started there to adopt, and then stopped.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code cannot start.
    pub async fn warm_up(&self, cwd: &AbsolutePathBuf) -> Result<ClaudeCatalog, BridgeError> {
        self.discover(cwd, /*announce_limits*/ true).await
    }

    /// Reads the installed harness's catalog without querying subscription limits.
    pub async fn model_catalog(&self, cwd: &AbsolutePathBuf) -> Result<ClaudeCatalog, BridgeError> {
        self.discover(cwd, /*announce_limits*/ false).await
    }

    async fn discover(
        &self,
        cwd: &AbsolutePathBuf,
        announce_limits: bool,
    ) -> Result<ClaudeCatalog, BridgeError> {
        let warmup = &self.inner.warmup;
        *lock(&warmup.cwd) = Some(cwd.clone());
        let mut start = loop {
            let mut starting = {
                let mut slot = lock(&warmup.spare);
                // Another caller may have warmed up while this one waited.
                if let Some(catalog) = self.cached_catalog() {
                    return Ok(catalog);
                }
                match &*slot {
                    SpareSlot::Starting(starting) => starting.clone(),
                    SpareSlot::Empty | SpareSlot::Ready(_) => {
                        let (done, starting) = watch::channel(false);
                        *slot = SpareSlot::Starting(starting);
                        break SpareStart {
                            slot: &warmup.spare,
                            done,
                            armed: true,
                        };
                    }
                }
            };
            // A starter that gives up drops its sender, which also ends the wait.
            let _ = starting.wait_for(|done| *done).await;
        };
        let binary = self.binary().await?;
        let id = uuid::Uuid::new_v4().to_string();
        let session = ClaudeCodeSession::start(
            binary,
            SessionLaunch::new(cwd.as_path()).with_session_id(&id),
        )
        .await?;
        let catalog = ClaudeCatalog::from(session.initialize_response());
        *lock(&warmup.catalog) = Some(catalog.clone());
        let controller = session.controller();
        let number = warmup.spares_started.fetch_add(1, Ordering::AcqRel);
        *lock(&warmup.spare) = SpareSlot::Ready(Box::new(Spare {
            id,
            cwd: cwd.clone(),
            session,
            number,
        }));
        start.armed = false;
        drop(start);
        let host = self.clone();
        tokio::spawn(async move {
            // The shell asks for limits at startup, before Claude Code is
            // running, so announce them once they are known.
            if announce_limits {
                host.announce_rate_limits(&controller).await;
            }
            tokio::time::sleep(host.inner.warmup.timing.spare_grace).await;
            host.stop_spare(Some(number)).await;
        });
        Ok(catalog)
    }

    /// The catalog learned by warming up, if that has happened.
    pub fn cached_catalog(&self) -> Option<ClaudeCatalog> {
        lock(&self.inner.warmup.catalog).clone()
    }

    /// Takes the spare process for a new session in `workspace`, when one
    /// was started for exactly that.
    pub(super) async fn take_spare(
        &self,
        workspace: &Workspace,
    ) -> Option<(String, ClaudeCodeSession)> {
        if !workspace.additional_dirs().is_empty() {
            return None;
        }
        self.spare_started().await;
        self.take_spare_if(|spare| &spare.cwd == workspace.cwd())
            .map(|spare| (spare.id, spare.session))
    }

    /// Stops the spare process, including one that is still starting:
    /// whichever it is, or only the `number`th one started.
    pub(super) async fn stop_spare(&self, number: Option<u64>) {
        self.spare_started().await;
        let stale = |spare: &Spare| number.is_none_or(|number| spare.number == number);
        if let Some(spare) = self.take_spare_if(stale)
            && let Err(error) = spare.session.shutdown().await
        {
            tracing::debug!("spare Claude Code process did not exit cleanly: {error}");
        }
    }

    /// Waits out a spare process that is still starting.
    async fn spare_started(&self) {
        loop {
            let mut starting = match &*lock(&self.inner.warmup.spare) {
                SpareSlot::Starting(starting) => starting.clone(),
                SpareSlot::Empty | SpareSlot::Ready(_) => return,
            };
            let _ = starting.wait_for(|done| *done).await;
        }
    }

    fn take_spare_if(&self, wanted: impl FnOnce(&Spare) -> bool) -> Option<Box<Spare>> {
        let mut slot = lock(&self.inner.warmup.spare);
        if !matches!(&*slot, SpareSlot::Ready(spare) if wanted(spare)) {
            return None;
        }
        match std::mem::replace(&mut *slot, SpareSlot::Empty) {
            SpareSlot::Ready(spare) => Some(spare),
            SpareSlot::Empty | SpareSlot::Starting(_) => None,
        }
    }

    /// The Claude subscription's limits.
    ///
    /// They are read from a running process when there is one. Otherwise the
    /// latest known limits are returned at once, and when those are old a
    /// short-lived process refreshes them in the background and announces
    /// the result, so the caller never waits for Claude Code to start.
    pub async fn rate_limits(&self) -> Option<ClaudeRateLimits> {
        let running = {
            let sessions: Vec<_> = lock(&self.inner.sessions).values().cloned().collect();
            sessions.iter().find_map(|live| live.running_controller())
        };
        let running = running.or_else(|| match &*lock(&self.inner.warmup.spare) {
            SpareSlot::Ready(spare) => Some(spare.session.controller()),
            SpareSlot::Empty | SpareSlot::Starting(_) => None,
        });
        match running {
            Some(controller) => {
                self.read_rate_limits(&controller).await;
            }
            None => self.probe_rate_limits(),
        }
        lock(&self.inner.warmup.rate_limits)
            .as_ref()
            .map(|(limits, _)| limits.clone())
    }

    /// Supplies a working directory for the first headless usage probe, before catalog discovery.
    pub async fn rate_limits_in(&self, cwd: &AbsolutePathBuf) -> Option<ClaudeRateLimits> {
        *lock(&self.inner.warmup.cwd) = Some(cwd.clone());
        self.rate_limits().await
    }

    /// Records limits Claude Code reported during a turn.
    ///
    /// Turns report only the overall limits. A model's limits are announced
    /// only after a usage read, which recorded them already, so they are
    /// ignored here.
    pub fn note_rate_limits(&self, snapshot: &RateLimitSnapshot) {
        if snapshot.limit_id.as_deref() != Some(CLAUDE_LIMIT_ID) {
            return;
        }
        let mut cached = lock(&self.inner.warmup.rate_limits);
        let merged = match cached.take() {
            // An event can leave out a window; keep the last one known.
            Some((mut current, _)) => {
                let overall = &mut current.overall;
                overall.primary = snapshot.primary.clone().or(overall.primary.take());
                overall.secondary = snapshot.secondary.clone().or(overall.secondary.take());
                current
            }
            None => ClaudeRateLimits {
                overall: snapshot.clone(),
                models: Vec::new(),
            },
        };
        *cached = Some((merged, Instant::now()));
    }

    /// Asks a running process for the limits and remembers them.
    async fn read_rate_limits(
        &self,
        controller: &ClaudeCodeController,
    ) -> Option<ClaudeRateLimits> {
        let reply = controller
            .request(ClaudeRequest::GetUsage {
                skip_behaviors: true,
            })
            .await
            .ok()?;
        let limits = usage::usage_limits(&reply)?;
        *lock(&self.inner.warmup.rate_limits) = Some((limits.clone(), Instant::now()));
        Some(limits)
    }

    /// Reads the limits and announces each snapshot, the overall limits first.
    async fn announce_rate_limits(&self, controller: &ClaudeCodeController) {
        let Some(limits) = self.read_rate_limits(controller).await else {
            return;
        };
        for rate_limits in std::iter::once(limits.overall).chain(limits.models) {
            let _ = self.inner.events.send(HostEvent::Notification(Box::new(
                ServerNotification::AccountRateLimitsUpdated(
                    AccountRateLimitsUpdatedNotification { rate_limits },
                ),
            )));
        }
    }

    /// Refreshes old limits in the background with a process that stores
    /// nothing and exits as soon as it has answered.
    fn probe_rate_limits(&self) {
        let warmup = &self.inner.warmup;
        let fresh = |read: &Instant| read.elapsed() < warmup.timing.rate_limits_max_age;
        if lock(&warmup.rate_limits)
            .as_ref()
            .is_some_and(|(_, read)| fresh(read))
        {
            return;
        }
        let Some(cwd) = lock(&warmup.cwd).clone() else {
            return;
        };
        {
            let mut probed = lock(&warmup.probed);
            if probed.as_ref().is_some_and(fresh) {
                return;
            }
            *probed = Some(Instant::now());
        }
        let host = self.clone();
        tokio::spawn(async move {
            let probe = async {
                let launch = SessionLaunch::new(cwd.as_path())
                    .with_session_id(uuid::Uuid::new_v4().to_string())
                    .ephemeral();
                let session = ClaudeCodeSession::start(host.binary().await?, launch).await?;
                host.announce_rate_limits(&session.controller()).await;
                session.shutdown().await?;
                Ok::<_, BridgeError>(())
            };
            if let Err(error) = probe.await {
                tracing::debug!("could not refresh the Claude limits: {error}");
            }
        });
    }
}

#[cfg(test)]
#[path = "warmup_tests.rs"]
mod tests;
