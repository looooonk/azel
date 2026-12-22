//! One Claude Code session Azel has opened: its process, if running, and the
//! translator that turns the process's output into app-server events.
//!
//! The process starts on demand. A resumed session that is only being read
//! never starts one, and a new session starts one in the background so its
//! first turn does not wait for Claude Code to launch.

use crate::BridgeError;
use crate::HostEvent;
use crate::Workspace;
use crate::approvals::Prompt;
use crate::threads::SessionChoices;
use crate::translate::Translator;
use azel_claude_code::ClaudeCodeBinary;
use azel_claude_code::ClaudeCodeController;
use azel_claude_code::ClaudeCodeError;
use azel_claude_code::ClaudeCodeSession;
use azel_claude_code::SessionLaunch;
use azel_claude_code::protocol::InputContent;
use azel_claude_code::protocol::InputMessage;
use azel_claude_code::protocol::PermissionMode;
use codex_app_server_protocol::RequestId;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ServerRequest;
use codex_app_server_protocol::ServerRequestResolvedNotification;
use codex_app_server_protocol::Turn;
use codex_app_server_protocol::UserInput;
use codex_app_server_protocol::WarningNotification;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::OnceLock;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering;
use tokio::sync::Notify;
use tokio::sync::mpsc;
use tokio::sync::oneshot;
use tokio::sync::watch;
use tokio::task::JoinHandle;

mod input;
mod reader;
mod settings;

pub(crate) use settings::apply_settings;
pub(crate) use settings::keep_permission_mode;
pub(crate) use settings::send_turn;

/// How a session's process is launched until it has a transcript of its own.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Origin {
    /// A session with no transcript yet, started with this ID.
    New,
    /// A stored session, resumed in place.
    Stored,
    /// A copy of another session, which gets its own ID. With `at`, the copy
    /// ends at that assistant message.
    ForkOf { parent: String, at: Option<String> },
}

/// Claude can first save a new parent after the user has opened a side chat.
/// Remember its project once it exists, so deleting the parent later still
/// allows the side chat to remove its own subagent files.
struct SideChatFolder {
    known: OnceLock<PathBuf>,
    home: Option<crate::ClaudeHome>,
    parent: String,
    id: String,
}

impl SideChatFolder {
    fn locate(&self) -> Option<&PathBuf> {
        if let Some(folder) = self.known.get() {
            return Some(folder);
        }
        let transcript = self.home.as_ref()?.transcript_path(&self.parent).ok()??;
        Some(
            self.known
                .get_or_init(|| transcript.with_file_name(&self.id)),
        )
    }
}

/// The effort level that turns on Claude Code's ultracode, which `--effort`
/// accepts at launch.
pub const ULTRACODE_EFFORT: &str = "ultracode";

/// The settings a turn runs with.
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct ThreadSettings {
    /// A model value from the catalog, such as `opus`.
    #[serde(default)]
    pub model: Option<String>,
    /// An effort level, such as `high`.
    #[serde(default)]
    pub effort: Option<String>,
    #[serde(default)]
    pub permission_mode: Option<PermissionMode>,
    /// Whether fast mode is on, for models that support it.
    #[serde(default)]
    pub fast_mode: Option<bool>,
}

/// State shared between the host and a session's reader task.
pub(crate) struct Shared {
    pub(crate) translator: Translator,
    pub(crate) prompts: HashMap<String, Prompt>,
    events: mpsc::UnboundedSender<HostEvent>,
}

impl Shared {
    /// Reports notifications to the TUI. Callers hold the session's lock, so
    /// the TUI sees them in the order the session's state changed.
    pub(crate) fn emit(&mut self, notifications: Vec<ServerNotification>) {
        self.translator.record(&notifications);
        for notification in notifications {
            let _ = self
                .events
                .send(HostEvent::Notification(Box::new(notification)));
        }
    }

    /// Asks the TUI to show a prompt.
    pub(crate) fn request(&self, request: ServerRequest) {
        let _ = self.events.send(HostEvent::Request(Box::new(request)));
    }

    /// Forgets the prompts `dropped` selects and tells the TUI they no longer
    /// wait for an answer, so none stays on screen with nothing to answer.
    pub(crate) fn drop_prompts(&mut self, dropped: impl Fn(&Prompt) -> bool) {
        let ids: Vec<String> = self
            .prompts
            .iter()
            .filter(|(_, prompt)| dropped(prompt))
            .map(|(id, _)| id.clone())
            .collect();
        if ids.is_empty() {
            return;
        }
        let thread_id = self.translator.thread_id().to_string();
        let mut events = Vec::with_capacity(ids.len() + 1);
        for id in ids {
            self.prompts.remove(&id);
            events.push(ServerNotification::ServerRequestResolved(
                ServerRequestResolvedNotification {
                    thread_id: thread_id.clone(),
                    request_id: RequestId::String(id),
                },
            ));
        }
        if self.prompts.is_empty() {
            events.extend(self.translator.waiting_status(/*flag*/ None));
        }
        self.emit(events);
    }
}

/// Serialize the final title write with manual renames, without locking during inference.
#[derive(PartialEq, Eq)]
pub(crate) enum TitleState {
    New,
    Generating,
    Closed,
}

pub(crate) struct LiveSession {
    pub(crate) id: String,
    pub(crate) cwd: AbsolutePathBuf,
    /// Directories besides `cwd` that the session may work in.
    pub(crate) additional_dirs: Vec<AbsolutePathBuf>,
    origin: Origin,
    pub(crate) title: tokio::sync::Mutex<TitleState>,
    /// Whether Claude Code stores a transcript of the session.
    pub(crate) persisted: bool,
    /// The folder Claude Code keeps for a side chat's subagents, which is
    /// removed once the chat's process has exited.
    side_chat_folder: Option<Arc<SideChatFolder>>,
    pub(crate) shared: Arc<Mutex<Shared>>,
    process: Mutex<Process>,
    /// The settings most recently applied to the process. The reader keeps
    /// its permission mode current with the mode Claude Code reports.
    pub(crate) applied: Arc<Mutex<ThreadSettings>>,
    /// The settings the next turn should run with.
    pub(crate) desired: Arc<Mutex<ThreadSettings>>,
    /// What to remember about the session once it has run a turn. A session
    /// that never runs one leaves nothing behind.
    pub(crate) unsaved: Mutex<Option<SessionChoices>>,
    /// Counts the user's interrupts, so a turn that was still starting when
    /// one arrived is not sent.
    interrupts: AtomicU64,
    /// Set when the session is closed for good; its process never restarts.
    closed: AtomicBool,
    /// Whether the session closes as soon as its running turn ends.
    pub(crate) closing: AtomicBool,
    /// Wakes whoever waits for the running turn to end.
    idle: Arc<Notify>,
    /// Requests in flight on a session opened only to serve them. `None`
    /// once the TUI has opened the session itself.
    pub(crate) borrowed: Mutex<Option<usize>>,
}

/// Whether a session's process is running.
enum Process {
    Stopped,
    /// Another caller is starting it; the receiver turns true once it is done.
    Starting(watch::Receiver<bool>),
    Running(Running),
}

/// Returns a starting process to `Stopped` if its start is abandoned midway,
/// such as when the turn that started it is cancelled.
struct StartGuard<'a> {
    process: &'a Mutex<Process>,
    done: watch::Sender<bool>,
    armed: bool,
}

impl Drop for StartGuard<'_> {
    fn drop(&mut self) {
        if self.armed {
            *lock(self.process) = Process::Stopped;
        }
        let _ = self.done.send(true);
    }
}

struct Running {
    controller: ClaudeCodeController,
    stop: Option<oneshot::Sender<()>>,
    /// Cleared by the reader once the process exits.
    alive: Arc<AtomicBool>,
    /// The task reading the process's output, which ends once it has exited.
    reader: JoinHandle<()>,
}

impl LiveSession {
    pub(crate) fn new(
        id: String,
        workspace: Workspace,
        origin: Origin,
        settings: ThreadSettings,
        events: mpsc::UnboundedSender<HostEvent>,
    ) -> Self {
        let translator = Translator::new(id.clone(), workspace.cwd().clone());
        Self {
            id,
            cwd: workspace.cwd().clone(),
            additional_dirs: workspace.additional_dirs().to_vec(),
            title: tokio::sync::Mutex::new(if origin == Origin::New {
                TitleState::New
            } else {
                TitleState::Closed
            }),
            origin,
            persisted: true,
            side_chat_folder: None,
            shared: Arc::new(Mutex::new(Shared {
                translator,
                prompts: HashMap::new(),
                events,
            })),
            process: Mutex::new(Process::Stopped),
            applied: Arc::new(Mutex::new(ThreadSettings::default())),
            desired: Arc::new(Mutex::new(settings)),
            unsaved: Mutex::new(None),
            interrupts: AtomicU64::new(0),
            closed: AtomicBool::new(false),
            closing: AtomicBool::new(false),
            idle: Arc::new(Notify::new()),
            borrowed: Mutex::new(None),
        }
    }

    /// Sets what to remember about the session once it has run a turn.
    pub(crate) fn remembering(self, choices: SessionChoices) -> Self {
        *lock(&self.unsaved) = Some(choices);
        self
    }

    /// Makes this a side chat: a session Claude Code stores no transcript of.
    /// Azel keeps its turns itself, after the `history` it starts from.
    ///
    /// Claude Code still keeps `folder` for the chat once it runs a subagent,
    /// so stopping the chat removes it. It is unknown while the session the
    /// chat copies has no transcript, which Claude Code needs to start the
    /// chat at all.
    pub(crate) fn ephemeral(
        mut self,
        history: Vec<Turn>,
        folder: Option<PathBuf>,
        home: Option<crate::ClaudeHome>,
        parent: &str,
    ) -> Self {
        self.persisted = false;
        let known = OnceLock::new();
        if let Some(folder) = folder {
            let _ = known.set(folder);
        }
        self.side_chat_folder = Some(Arc::new(SideChatFolder {
            known,
            home,
            parent: parent.to_owned(),
            id: self.id.clone(),
        }));
        let translator = Translator::new(self.id.clone(), self.cwd.clone()).with_history(history);
        lock(&self.shared).translator = translator;
        self
    }

    /// Adopts an already-started process, such as the host's spare.
    pub(crate) fn adopt(&self, session: ClaudeCodeSession, applied: ThreadSettings) {
        *lock(&self.applied) = applied;
        let running = self.spawn_reader(session);
        *lock(&self.process) = Process::Running(running);
    }

    pub(crate) fn emit(&self, events: Vec<ServerNotification>) {
        lock(&self.shared).emit(events);
    }

    /// How many times the user has interrupted the session.
    pub(crate) fn interrupts(&self) -> u64 {
        self.interrupts.load(Ordering::Acquire)
    }

    /// Notes an interrupt, which cancels a turn that has not been sent yet.
    pub(crate) fn note_interrupt(&self) {
        self.interrupts.fetch_add(1, Ordering::AcqRel);
    }

    /// Wakes whoever waits for the session to go idle or stop closing.
    pub(crate) fn notify_idle(&self) {
        self.idle.notify_waiters();
    }

    /// Waits for the running turn to end. Returns false when the session
    /// stopped closing before then.
    pub(crate) async fn idle_while_closing(&self) -> bool {
        loop {
            let mut notified = std::pin::pin!(self.idle.notified());
            notified.as_mut().enable();
            if !self.closing.load(Ordering::Acquire) {
                return false;
            }
            if !lock(&self.shared).translator.is_busy() {
                return true;
            }
            notified.await;
        }
    }

    /// Returns a controller for the running process, starting it if needed.
    /// `has_transcript` reports whether Claude Code has stored the session,
    /// and is only asked when a process must start.
    pub(crate) async fn controller(
        &self,
        binary: &ClaudeCodeBinary,
        agent_tools: Option<&str>,
        has_transcript: impl FnOnce() -> bool,
    ) -> Result<ClaudeCodeController, BridgeError> {
        let guard = loop {
            let mut waiting = {
                let mut process = lock(&self.process);
                if self.closed.load(Ordering::Acquire) {
                    return Err(BridgeError::UnknownSession(self.id.clone()));
                }
                match &*process {
                    Process::Running(running) if running.alive.load(Ordering::Acquire) => {
                        return Ok(running.controller.clone());
                    }
                    Process::Starting(waiting) => waiting.clone(),
                    Process::Running(_) | Process::Stopped => {
                        let (done, waiting) = watch::channel(false);
                        *process = Process::Starting(waiting);
                        break StartGuard {
                            process: &self.process,
                            done,
                            armed: true,
                        };
                    }
                }
            };
            // A starter that gives up drops its sender, which also ends the wait.
            let _ = waiting.wait_for(|done| *done).await;
        };
        let desired = lock(&self.desired).clone();
        let mut launch = self.launch(&desired, self.persisted && has_transcript());
        if let Some(config) = agent_tools {
            launch = launch.with_agent_tools(config.to_owned());
        }
        self.warn_of_missing_dirs();
        let mut guard = guard;
        let session = ClaudeCodeSession::start(binary, launch).await?;
        if let Some(folder) = &self.side_chat_folder {
            folder.locate();
        }
        let started = {
            let mut process = lock(&self.process);
            if self.closed.load(Ordering::Acquire) {
                Err(session)
            } else {
                *lock(&self.applied) = ThreadSettings {
                    fast_mode: None,
                    ..desired
                };
                let started = self.spawn_reader(session);
                let controller = started.controller.clone();
                *process = Process::Running(started);
                Ok(controller)
            }
        };
        guard.armed = false;
        match started {
            Ok(controller) => Ok(controller),
            // The session was closed while its process was starting.
            Err(session) => {
                if let Err(error) = session.shutdown().await {
                    tracing::debug!("Claude Code did not shut down cleanly: {error}");
                }
                Err(BridgeError::UnknownSession(self.id.clone()))
            }
        }
    }

    /// The command line for the session's next process.
    ///
    /// A session's origin says how to create it. Once Claude Code has stored
    /// it, every later process continues that transcript instead, whichever
    /// way the session began: creating a session that exists fails, and so
    /// does resuming one that was never written.
    fn launch(&self, desired: &ThreadSettings, has_transcript: bool) -> SessionLaunch {
        let mut launch = SessionLaunch::new(self.cwd.as_path());
        launch = match &self.origin {
            _ if has_transcript => launch.resume(&self.id),
            Origin::New => launch.with_session_id(&self.id),
            Origin::Stored => launch.resume(&self.id),
            Origin::ForkOf { parent, at } => {
                let fork = launch.fork(parent).with_session_id(&self.id);
                match at {
                    Some(at) => fork.resume_at(at),
                    None => fork,
                }
            }
        };
        if !self.persisted {
            launch = launch.ephemeral();
        }
        // A project root that has since been moved must not stop the session.
        launch = launch.additional_dirs(
            self.additional_dirs
                .iter()
                .map(AbsolutePathBuf::as_path)
                .filter(|dir| dir.is_dir()),
        );
        if let Some(model) = &desired.model {
            launch = launch.model(model);
        }
        if let Some(effort) = &desired.effort {
            launch = launch.effort(effort);
        }
        if let Some(mode) = &desired.permission_mode {
            launch = launch.permission_mode(mode.clone());
        }
        launch
    }

    /// Tells the user which project roots the next process starts without,
    /// because they are no longer directories.
    fn warn_of_missing_dirs(&self) {
        let missing: Vec<String> = self
            .additional_dirs
            .iter()
            .filter(|dir| !dir.as_path().is_dir())
            .map(|dir| dir.as_path().display().to_string())
            .collect();
        if missing.is_empty() {
            return;
        }
        let message = format!(
            "Claude Code is starting without access to {}: not a directory anymore.",
            missing.join(", ")
        );
        self.emit(vec![ServerNotification::Warning(WarningNotification {
            thread_id: Some(self.id.clone()),
            message,
        })]);
    }

    /// The controller of the running process, without starting one.
    pub(crate) fn running_controller(&self) -> Option<ClaudeCodeController> {
        match &*lock(&self.process) {
            Process::Running(running) if running.alive.load(Ordering::Acquire) => {
                Some(running.controller.clone())
            }
            Process::Running(_) | Process::Starting(_) | Process::Stopped => None,
        }
    }

    /// Sends a user turn's input to Claude Code. A turn's ID becomes the
    /// prompt's transcript record ID, so the turn can be found there later.
    pub(crate) async fn send_input(
        controller: &ClaudeCodeController,
        input: &[UserInput],
        record_uuid: Option<&str>,
    ) -> Result<(), ClaudeCodeError> {
        let blocks = input::input_blocks(input);
        let message = match blocks.as_slice() {
            [InputContent::Text { text }] => InputMessage::user_text(text.clone()),
            _ => InputMessage::user_blocks(blocks),
        };
        let message = match record_uuid {
            Some(uuid) => message.with_uuid(uuid),
            None => message,
        };
        controller.send_user(message).await
    }

    /// Closes the session for good and asks its process to exit. Prompts
    /// still waiting are withdrawn. The returned task ends once the process
    /// has exited and, for a side chat, the folder Claude Code kept for it
    /// is removed.
    pub(crate) fn stop(&self) -> Option<JoinHandle<()>> {
        self.closed.store(true, Ordering::Release);
        lock(&self.shared).drop_prompts(|_| true);
        let process = std::mem::replace(&mut *lock(&self.process), Process::Stopped);
        let exited = match process {
            Process::Running(mut running) => {
                if let Some(stop) = running.stop.take() {
                    // The reader has already gone when the process exited by itself.
                    let _ = stop.send(());
                }
                Some(running.reader)
            }
            Process::Starting(mut finished) => Some(tokio::spawn(async move {
                // The starter shuts the new process down if it finds the session closed.
                let _ = finished.wait_for(|done| *done).await;
            })),
            Process::Stopped => None,
        };
        let Some(folder) = self.side_chat_folder.clone() else {
            return exited;
        };
        Some(tokio::spawn(async move {
            // Claude Code writes to the folder for as long as it runs.
            if let Some(exited) = exited {
                // A reader that panicked has nothing left to wait for.
                let _ = exited.await;
            }
            if let Some(folder) = folder.locate()
                && let Err(error) = crate::threads::delete_side_chat_folder(folder)
            {
                tracing::warn!("could not remove what Claude Code kept of a side chat: {error}");
            }
        }))
    }

    fn spawn_reader(&self, session: ClaudeCodeSession) -> Running {
        let controller = session.controller();
        let (stop, stopped) = oneshot::channel();
        let alive = Arc::new(AtomicBool::new(true));
        let reader = tokio::spawn(reader::read_session(
            session,
            stopped,
            reader::Reader {
                shared: self.shared.clone(),
                desired: self.desired.clone(),
                applied: self.applied.clone(),
                controller: controller.clone(),
                alive: alive.clone(),
                idle: self.idle.clone(),
            },
        ));
        Running {
            controller,
            stop: Some(stop),
            alive,
            reader,
        }
    }
}

pub(crate) fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}
