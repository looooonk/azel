//! One Claude Code session Azel has opened: its process, if running, and the
//! translator that turns the process's output into app-server events.
//!
//! The process starts on demand. A resumed session that is only being read
//! never starts one, and a new session starts one in the background so its
//! first turn does not wait for Claude Code to launch.

use crate::HostEvent;
use crate::approvals;
use crate::approvals::Prompt;
use crate::translate::Translator;
use azel_claude_code::ClaudeCodeBinary;
use azel_claude_code::ClaudeCodeController;
use azel_claude_code::ClaudeCodeError;
use azel_claude_code::ClaudeCodeSession;
use azel_claude_code::SessionLaunch;
use azel_claude_code::protocol::ClaudeRequest;
use azel_claude_code::protocol::HostRequest;
use azel_claude_code::protocol::ImageSource;
use azel_claude_code::protocol::InputContent;
use azel_claude_code::protocol::InputMessage;
use azel_claude_code::protocol::OutputMessage;
use azel_claude_code::protocol::PermissionMode;
use azel_claude_code::protocol::SystemMessage;
use codex_app_server_protocol::ImageReference;
use codex_app_server_protocol::RequestId;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ThreadActiveFlag;
use codex_app_server_protocol::UserInput;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::collections::HashMap;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;
use tokio::sync::mpsc;
use tokio::sync::oneshot;
use tokio::sync::watch;

/// How a session's process is launched the first time it starts.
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
}

pub(crate) struct LiveSession {
    pub(crate) id: String,
    pub(crate) cwd: AbsolutePathBuf,
    origin: Mutex<Origin>,
    pub(crate) shared: Arc<Mutex<Shared>>,
    process: Mutex<Process>,
    /// The settings most recently applied to the process. The reader keeps
    /// its permission mode current with the mode Claude Code reports.
    pub(crate) applied: Arc<Mutex<ThreadSettings>>,
    /// The settings the next turn should run with.
    pub(crate) desired: Arc<Mutex<ThreadSettings>>,
    events: mpsc::UnboundedSender<HostEvent>,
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
}

impl LiveSession {
    pub(crate) fn new(
        id: String,
        cwd: AbsolutePathBuf,
        origin: Origin,
        settings: ThreadSettings,
        events: mpsc::UnboundedSender<HostEvent>,
    ) -> Self {
        let translator = Translator::new(id.clone(), cwd.clone());
        Self {
            id,
            cwd,
            origin: Mutex::new(origin),
            shared: Arc::new(Mutex::new(Shared {
                translator,
                prompts: HashMap::new(),
            })),
            process: Mutex::new(Process::Stopped),
            applied: Arc::new(Mutex::new(ThreadSettings::default())),
            desired: Arc::new(Mutex::new(settings)),
            events,
        }
    }

    /// Adopts an already-started process, such as the host's spare.
    pub(crate) async fn adopt(&self, session: ClaudeCodeSession, applied: ThreadSettings) {
        *lock(&self.applied) = applied;
        let running = self.spawn_reader(session);
        *lock(&self.process) = Process::Running(running);
    }

    pub(crate) fn emit(&self, events: Vec<ServerNotification>) {
        for event in events {
            let _ = self.events.send(HostEvent::Notification(Box::new(event)));
        }
    }

    /// Returns a controller for the running process, starting it if needed.
    pub(crate) async fn controller(
        &self,
        binary: &ClaudeCodeBinary,
    ) -> Result<ClaudeCodeController, ClaudeCodeError> {
        let guard = loop {
            let mut waiting = {
                let mut process = lock(&self.process);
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
        let origin = lock(&self.origin).clone();
        let mut launch = SessionLaunch::new(self.cwd.as_path());
        launch = match &origin {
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
        if let Some(model) = &desired.model {
            launch = launch.model(model);
        }
        if let Some(effort) = &desired.effort {
            launch = launch.effort(effort);
        }
        if let Some(mode) = &desired.permission_mode {
            launch = launch.permission_mode(mode.clone());
        }
        let mut guard = guard;
        let session = ClaudeCodeSession::start(binary, launch).await?;
        // Once the process has written a transcript, later launches resume it.
        *lock(&self.origin) = Origin::Stored;
        *lock(&self.applied) = ThreadSettings {
            fast_mode: None,
            ..desired
        };
        let started = self.spawn_reader(session);
        let controller = started.controller.clone();
        *lock(&self.process) = Process::Running(started);
        guard.armed = false;
        Ok(controller)
    }

    /// The controller of the running process, without starting one.
    pub(crate) async fn running_controller(&self) -> Option<ClaudeCodeController> {
        match &*lock(&self.process) {
            Process::Running(running) if running.alive.load(Ordering::Acquire) => {
                Some(running.controller.clone())
            }
            Process::Running(_) | Process::Starting(_) | Process::Stopped => None,
        }
    }

    /// Applies settings that changed since the last turn.
    pub(crate) async fn apply_settings(
        &self,
        controller: &ClaudeCodeController,
    ) -> Result<(), ClaudeCodeError> {
        let desired = lock(&self.desired).clone();
        let applied = lock(&self.applied).clone();
        if desired.model.is_some() && desired.model != applied.model {
            controller
                .set_model(desired.model.clone().unwrap_or_default())
                .await?;
        }
        let mut flags = serde_json::Map::new();
        if let Some(effort) = &desired.effort
            && desired.effort != applied.effort
        {
            // Ultracode is xhigh effort plus a session switch, as `/effort
            // ultracode` sets it; leaving it turns the switch back off.
            let was_ultracode = applied.effort.as_deref() == Some(ULTRACODE_EFFORT);
            let level = if effort == ULTRACODE_EFFORT {
                "xhigh"
            } else {
                effort
            };
            flags.insert("effortLevel".to_string(), level.into());
            if effort == ULTRACODE_EFFORT || was_ultracode {
                flags.insert("ultracode".to_string(), (effort == ULTRACODE_EFFORT).into());
            }
        }
        if desired.fast_mode.is_some() && desired.fast_mode != applied.fast_mode {
            flags.insert("fastMode".to_string(), desired.fast_mode.into());
        }
        if !flags.is_empty() {
            controller
                .request(ClaudeRequest::ApplyFlagSettings {
                    settings: serde_json::Value::Object(flags),
                })
                .await?;
        }
        if let Some(mode) = &desired.permission_mode
            && applied.permission_mode.as_ref() != Some(mode)
        {
            controller.set_permission_mode(mode.clone()).await?;
        }
        *lock(&self.applied) = desired;
        Ok(())
    }

    /// Sends a user turn's input to Claude Code. A turn's ID becomes the
    /// prompt's transcript record ID, so the turn can be found there later.
    pub(crate) async fn send_input(
        controller: &ClaudeCodeController,
        input: &[UserInput],
        record_uuid: Option<&str>,
    ) -> Result<(), ClaudeCodeError> {
        let blocks = input_blocks(input);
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

    /// Stops the process, if running.
    pub(crate) async fn stop(&self) {
        let process = std::mem::replace(&mut *lock(&self.process), Process::Stopped);
        if let Process::Running(mut running) = process
            && let Some(stop) = running.stop.take()
        {
            let _ = stop.send(());
        }
    }

    fn spawn_reader(&self, session: ClaudeCodeSession) -> Running {
        let controller = session.controller();
        let (stop, stopped) = oneshot::channel();
        let alive = Arc::new(AtomicBool::new(true));
        tokio::spawn(read_session(
            session,
            stopped,
            Reader {
                shared: self.shared.clone(),
                desired: self.desired.clone(),
                applied: self.applied.clone(),
                events: self.events.clone(),
                controller: controller.clone(),
                alive: alive.clone(),
            },
        ));
        Running {
            controller,
            stop: Some(stop),
            alive,
        }
    }
}

/// What a session's reader task shares with the session.
struct Reader {
    shared: Arc<Mutex<Shared>>,
    desired: Arc<Mutex<ThreadSettings>>,
    applied: Arc<Mutex<ThreadSettings>>,
    events: mpsc::UnboundedSender<HostEvent>,
    controller: ClaudeCodeController,
    alive: Arc<AtomicBool>,
}

/// Reads one process's output until it exits or Azel stops it.
async fn read_session(
    mut session: ClaudeCodeSession,
    mut stopped: oneshot::Receiver<()>,
    reader: Reader,
) {
    let Reader {
        shared,
        desired,
        applied,
        events,
        controller,
        alive,
    } = reader;
    let emit = |notifications: Vec<ServerNotification>| {
        for event in notifications {
            let _ = events.send(HostEvent::Notification(Box::new(event)));
        }
    };
    loop {
        let message = tokio::select! {
            message = session.next_message() => message,
            _ = &mut stopped => {
                alive.store(false, Ordering::Release);
                if let Err(error) = session.shutdown().await {
                    tracing::warn!("Claude Code did not shut down cleanly: {error}");
                }
                return;
            }
        };
        let Some(message) = message else {
            break;
        };
        let reported_mode = match &message {
            OutputMessage::System(SystemMessage::Init(init)) => Some(&init.permission_mode),
            OutputMessage::System(SystemMessage::Status {
                permission_mode, ..
            }) => permission_mode.as_ref(),
            _ => None,
        };
        if let Some(mode) = reported_mode {
            keep_permission_mode(&desired, &applied, mode.clone());
        }
        match &message {
            OutputMessage::ControlRequest(request) => {
                if let HostRequest::CanUseTool(permission) = &request.request {
                    let request_id = format!(
                        "{}{}",
                        approvals::CLAUDE_REQUEST_PREFIX,
                        uuid::Uuid::new_v4()
                    );
                    let mut state = lock(&shared);
                    let (turn_id, opened) = state.translator.current_turn();
                    let thread_id = state.translator.thread_id().to_string();
                    let cwd = state.translator.cwd().clone();
                    let (server_request, kind) = approvals::present(
                        RequestId::String(request_id.clone()),
                        permission,
                        &thread_id,
                        &turn_id,
                        &cwd,
                        crate::translate::now_ms(),
                    );
                    state.prompts.insert(
                        request_id.clone(),
                        Prompt {
                            claude_request_id: request.request_id.clone(),
                            kind,
                            input: permission.input.clone(),
                            suggestions: permission.permission_suggestions.clone(),
                        },
                    );
                    let flag = match &state.prompts[&request_id].kind {
                        approvals::PromptKind::Questions(_) | approvals::PromptKind::PlanExit => {
                            ThreadActiveFlag::WaitingOnUserInput
                        }
                        approvals::PromptKind::Command | approvals::PromptKind::FileChange => {
                            ThreadActiveFlag::WaitingOnApproval
                        }
                    };
                    let waiting = state.translator.waiting_status(Some(flag));
                    drop(state);
                    emit(opened);
                    emit(waiting.into_iter().collect());
                    let _ = events.send(HostEvent::Request(Box::new(server_request)));
                }
            }
            OutputMessage::ControlCancelRequest { request_id } => {
                lock(&shared)
                    .prompts
                    .retain(|_, prompt| &prompt.claude_request_id != request_id);
            }
            OutputMessage::System(SystemMessage::Init(_)) => {}
            _ => {
                let translation = lock(&shared).translator.translate(&message);
                emit(translation.events);
                if let Some(next) = translation.send
                    && let Err(error) =
                        LiveSession::send_input(&controller, &next.input, Some(&next.id)).await
                {
                    tracing::warn!("could not send a queued turn to Claude Code: {error}");
                }
            }
        }
    }
    alive.store(false, Ordering::Release);
    let reason = match session.shutdown().await {
        Ok(status) if status.success() => "Claude Code exited.".to_string(),
        Ok(status) => format!("Claude Code exited unexpectedly ({status})."),
        Err(error) => format!("Claude Code exited unexpectedly: {error}"),
    };
    let mut state = lock(&shared);
    let exited = if state.translator.is_busy() {
        state.translator.process_exited(reason)
    } else {
        Vec::new()
    };
    state.prompts.clear();
    drop(state);
    emit(exited);
}

/// Records the permission mode Claude Code reports as both applied and
/// desired. Claude Code changes modes on its own, such as entering plan mode
/// or leaving it once a plan is approved, so later turns keep its mode
/// instead of returning to the last one Azel sent.
pub(crate) fn keep_permission_mode(
    desired: &Mutex<ThreadSettings>,
    applied: &Mutex<ThreadSettings>,
    mode: PermissionMode,
) {
    lock(applied).permission_mode = Some(mode.clone());
    lock(desired).permission_mode = Some(mode);
}

/// Converts Azel's user input into Claude Code content blocks.
fn input_blocks(input: &[UserInput]) -> Vec<InputContent> {
    let mut blocks = Vec::new();
    let mut text = String::new();
    for item in input {
        match item {
            UserInput::Text { text: part, .. } => text.push_str(part),
            UserInput::Mention { path, .. } => {
                text.push('@');
                text.push_str(path);
            }
            UserInput::Skill { name, .. } => {
                text.push('/');
                text.push_str(name);
            }
            UserInput::LocalImage { path, .. } => match image_block(path) {
                Ok(image) => blocks.push(image),
                Err(error) => tracing::warn!("could not attach {}: {error}", path.display()),
            },
            UserInput::Image {
                image: ImageReference::Inline { url },
                ..
            } => {
                if let Some(image) = data_url_block(url) {
                    blocks.push(image);
                }
            }
            UserInput::Image {
                image: ImageReference::File { .. },
                ..
            } => tracing::warn!("Claude Code sessions cannot attach uploaded image files"),
            UserInput::Audio { .. } | UserInput::LocalAudio { .. } => {}
        }
    }
    if !text.is_empty() || blocks.is_empty() {
        blocks.insert(0, InputContent::Text { text });
    }
    blocks
}

fn image_block(path: &std::path::Path) -> std::io::Result<InputContent> {
    use base64::Engine;
    let bytes = std::fs::read(path)?;
    let media_type = match path
        .extension()
        .and_then(|ext| ext.to_str())
        .map(str::to_ascii_lowercase)
        .as_deref()
    {
        Some("jpg" | "jpeg") => "image/jpeg",
        Some("gif") => "image/gif",
        Some("webp") => "image/webp",
        _ => "image/png",
    };
    Ok(InputContent::Image {
        source: ImageSource::Base64 {
            media_type: media_type.to_string(),
            data: base64::engine::general_purpose::STANDARD.encode(bytes),
        },
    })
}

fn data_url_block(url: &str) -> Option<InputContent> {
    let rest = url.strip_prefix("data:")?;
    let (media_type, data) = rest.split_once(";base64,")?;
    Some(InputContent::Image {
        source: ImageSource::Base64 {
            media_type: media_type.to_string(),
            data: data.to_string(),
        },
    })
}

pub(crate) fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}
