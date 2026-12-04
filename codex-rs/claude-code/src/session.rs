//! A running headless Claude Code session.
//!
//! The session owns one `claude` child process. A reader task decodes its
//! stdout: replies to Azel's own control requests resolve the matching
//! request, and every other message is delivered through
//! [`ClaudeCodeSession::next_message`]. Host requests Azel cannot handle are
//! answered with an error immediately so Claude Code never waits on them.
//!
//! A writer task owns stdin. Everything else hands it lines through a
//! channel, so the reader never blocks on a full stdin pipe and no lock is
//! held across an await.

use crate::binary::ClaudeCodeBinary;
use crate::error::ClaudeCodeError;
use crate::launch::SessionLaunch;
use crate::protocol::ClaudeRequest;
use crate::protocol::ControlResponse;
use crate::protocol::HostRequest;
use crate::protocol::HostResponse;
use crate::protocol::InboundControlRequest;
use crate::protocol::InitializeResponse;
use crate::protocol::InputContent;
use crate::protocol::InputMessage;
use crate::protocol::OutputMessage;
use crate::protocol::PermissionDecision;
use crate::protocol::PermissionMode;
use crate::protocol::UnrecognizedReason;
use crate::version::Compatibility;
use serde::Deserialize;
use std::collections::HashMap;
use std::collections::VecDeque;
use std::process::ExitStatus;
use std::process::Stdio;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering;
use std::time::Duration;
use tokio::io::AsyncBufReadExt;
use tokio::io::AsyncWriteExt;
use tokio::io::BufReader;
use tokio::process::Child;
use tokio::process::ChildStdin;
use tokio::sync::mpsc;
use tokio::sync::oneshot;
use tokio::sync::watch;

/// Control requests are answered locally by Claude Code, without a model call.
const CONTROL_TIMEOUT: Duration = Duration::from_secs(30);
/// How long a closed session may take to flush its transcript and exit.
const SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(10);
/// Stderr lines kept to explain an unexpected exit.
const STDERR_TAIL_LINES: usize = 40;
/// How long to wait for a closed session's last stderr lines.
const STDERR_DRAIN_TIMEOUT: Duration = Duration::from_secs(2);

type PendingRequests = Arc<Mutex<HashMap<String, oneshot::Sender<ControlResponse>>>>;

/// A headless Claude Code session started by Azel.
pub struct ClaudeCodeSession {
    child: Child,
    connection: Connection,
    messages: mpsc::UnboundedReceiver<OutputMessage>,
    initialize: InitializeResponse,
}

impl ClaudeCodeSession {
    /// Starts `claude` and completes the `initialize` handshake.
    ///
    /// The child inherits Azel's environment, resolving a relative Claude home
    /// before changing directories. Claude Code selects its own authentication.
    ///
    /// # Errors
    ///
    /// Fails when the release is older than the supported minimum, when the
    /// working directory is gone, when the process cannot start, or when the
    /// handshake fails.
    pub async fn start(
        binary: &ClaudeCodeBinary,
        launch: SessionLaunch,
    ) -> Result<Self, ClaudeCodeError> {
        if let Compatibility::TooOld { minimum } = binary.compatibility() {
            return Err(ClaudeCodeError::UnsupportedVersion {
                found: binary.version().clone(),
                minimum,
            });
        }
        // Spawning in a missing directory fails with an error that names only
        // the executable, so check the directory first.
        let cwd = launch.cwd();
        match std::fs::metadata(cwd) {
            Ok(metadata) if metadata.is_dir() => {}
            Ok(_) => {
                return Err(ClaudeCodeError::WorkingDirectory {
                    path: cwd.to_path_buf(),
                    source: std::io::Error::from(std::io::ErrorKind::NotADirectory),
                });
            }
            Err(source) => {
                return Err(ClaudeCodeError::WorkingDirectory {
                    path: cwd.to_path_buf(),
                    source,
                });
            }
        }
        let mut command = tokio::process::Command::new(binary.path());
        if let Some(root) = crate::ClaudeHome::configured_root() {
            command.env("CLAUDE_CONFIG_DIR", root);
        }
        let mut child = command
            .args(launch.arguments())
            .current_dir(cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .map_err(|source| ClaudeCodeError::Spawn {
                path: binary.path().to_path_buf(),
                source,
            })?;
        let (Some(stdin), Some(stdout), Some(stderr)) =
            (child.stdin.take(), child.stdout.take(), child.stderr.take())
        else {
            return Err(ClaudeCodeError::Protocol(
                "Claude Code started without piped standard streams".to_string(),
            ));
        };

        let (stderr_drained_sender, stderr_drained_receiver) = watch::channel(false);
        let (writer, commands) = mpsc::unbounded_channel();
        tokio::spawn(write_stdin(stdin, commands));
        let connection = Connection {
            writer,
            pending: PendingRequests::default(),
            next_request: Arc::new(AtomicU64::new(1)),
            stderr_tail: Arc::new(Mutex::new(VecDeque::new())),
            stderr_drained: stderr_drained_receiver,
        };
        let (sender, messages) = mpsc::unbounded_channel();
        tokio::spawn(read_stdout(stdout, connection.clone(), sender));
        tokio::spawn(read_stderr(
            stderr,
            connection.stderr_tail.clone(),
            stderr_drained_sender,
        ));

        let payload = connection.request(ClaudeRequest::Initialize {}).await?;
        let initialize = InitializeResponse::deserialize(&payload).map_err(|error| {
            ClaudeCodeError::Protocol(format!("unexpected initialize reply: {error}"))
        })?;
        Ok(Self {
            child,
            connection,
            messages,
            initialize,
        })
    }

    /// Models, commands, and settings reported by the `initialize` handshake.
    pub fn initialize_response(&self) -> &InitializeResponse {
        &self.initialize
    }

    /// Waits for the next message. Returns `None` once Claude Code's output
    /// has ended, after which [`ClaudeCodeSession::shutdown`] reports why.
    pub async fn next_message(&mut self) -> Option<OutputMessage> {
        self.messages.recv().await
    }

    /// A handle for sending turns and control requests while another task
    /// reads this session's messages.
    pub fn controller(&self) -> ClaudeCodeController {
        ClaudeCodeController {
            connection: self.connection.clone(),
        }
    }

    /// Closes stdin so Claude Code finishes and exits, killing it if it does
    /// not exit in time.
    ///
    /// # Errors
    ///
    /// Fails when waiting for or killing the process fails.
    pub async fn shutdown(mut self) -> Result<ExitStatus, ClaudeCodeError> {
        // Already-queued lines are written first; a writer that has stopped
        // has closed stdin already.
        let _ = self.connection.writer.send(WriterCommand::Close);
        match tokio::time::timeout(SHUTDOWN_TIMEOUT, self.child.wait()).await {
            Ok(status) => status.map_err(ClaudeCodeError::Io),
            Err(_) => {
                self.child.kill().await.map_err(ClaudeCodeError::Io)?;
                self.child.wait().await.map_err(ClaudeCodeError::Io)
            }
        }
    }
}

/// A cloneable handle to a running session's input.
///
/// Sends turns, answers permission prompts, and makes control requests. It
/// stops working once the session closes.
#[derive(Clone)]
pub struct ClaudeCodeController {
    connection: Connection,
}

impl ClaudeCodeController {
    /// Sends a plain-text user turn. Sent during a running turn, Claude Code
    /// adds it to that turn at the next tool boundary.
    ///
    /// # Errors
    ///
    /// Fails when the session has closed.
    pub async fn send_text(&self, text: impl Into<String>) -> Result<(), ClaudeCodeError> {
        self.connection.write(&InputMessage::user_text(text)).await
    }

    /// Sends a user turn made of content blocks, such as text with images.
    ///
    /// # Errors
    ///
    /// Fails when the session has closed.
    pub async fn send_blocks(&self, blocks: Vec<InputContent>) -> Result<(), ClaudeCodeError> {
        self.connection
            .write(&InputMessage::user_blocks(blocks))
            .await
    }

    /// Sends a user turn built with [`InputMessage::user_text`] or
    /// [`InputMessage::user_blocks`], such as one with a chosen record ID.
    ///
    /// # Errors
    ///
    /// Fails when the message is not a user turn or the session has closed.
    pub async fn send_user(&self, message: InputMessage) -> Result<(), ClaudeCodeError> {
        if !matches!(message, InputMessage::User { .. }) {
            return Err(ClaudeCodeError::Protocol(
                "send_user only sends user turns".to_string(),
            ));
        }
        self.connection.write(&message).await
    }

    /// Answers a permission prompt received as a `can_use_tool` request.
    ///
    /// # Errors
    ///
    /// Fails when the session has closed.
    pub async fn respond_to_permission(
        &self,
        request_id: impl Into<String>,
        decision: PermissionDecision,
    ) -> Result<(), ClaudeCodeError> {
        let response = HostResponse::Success {
            request_id: request_id.into(),
            response: decision,
        };
        self.connection
            .write(&InputMessage::ControlResponse { response })
            .await
    }

    /// Stops the running turn.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code rejects the request or the session has closed.
    pub async fn interrupt(&self) -> Result<(), ClaudeCodeError> {
        self.connection
            .request(ClaudeRequest::Interrupt {})
            .await
            .map(drop)
    }

    /// Switches the session to another model, such as `haiku`.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code rejects the model or the session has closed.
    pub async fn set_model(&self, model: impl Into<String>) -> Result<(), ClaudeCodeError> {
        let request = ClaudeRequest::SetModel {
            model: Some(model.into()),
        };
        self.connection.request(request).await.map(drop)
    }

    /// Returns the session to its default model.
    ///
    /// # Errors
    ///
    /// Fails when the session has closed.
    pub async fn reset_model(&self) -> Result<(), ClaudeCodeError> {
        let request = ClaudeRequest::SetModel { model: None };
        self.connection.request(request).await.map(drop)
    }

    /// Changes how Claude Code decides whether tool calls need approval.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code rejects the mode or the session has closed.
    pub async fn set_permission_mode(&self, mode: PermissionMode) -> Result<(), ClaudeCodeError> {
        let request = ClaudeRequest::SetPermissionMode { mode };
        self.connection.request(request).await.map(drop)
    }

    /// Sends a control request and returns Claude Code's reply payload.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code rejects the request or the session has closed.
    pub async fn request(
        &self,
        request: ClaudeRequest,
    ) -> Result<serde_json::Value, ClaudeCodeError> {
        self.connection.request(request).await
    }
}

/// The parts of a session shared with its reader task.
#[derive(Clone)]
struct Connection {
    writer: mpsc::UnboundedSender<WriterCommand>,
    pending: PendingRequests,
    next_request: Arc<AtomicU64>,
    stderr_tail: Arc<Mutex<VecDeque<String>>>,
    stderr_drained: watch::Receiver<bool>,
}

impl Connection {
    /// Writes one line and waits until it reaches Claude Code's stdin.
    async fn write(&self, message: &InputMessage) -> Result<(), ClaudeCodeError> {
        let (written, done) = oneshot::channel();
        let line = encode(message)?;
        self.writer
            .send(WriterCommand::Line { line, written })
            .map_err(|_| self.closed())?;
        match done.await {
            Ok(true) => Ok(()),
            Ok(false) | Err(_) => Err(self.closed()),
        }
    }

    /// Sends a control request and returns the success payload.
    async fn request(&self, request: ClaudeRequest) -> Result<serde_json::Value, ClaudeCodeError> {
        let subtype = request.subtype();
        let request_id = format!("azel-{}", self.next_request.fetch_add(1, Ordering::Relaxed));
        let (sender, receiver) = oneshot::channel();
        lock(&self.pending).insert(request_id.clone(), sender);
        let message = InputMessage::ControlRequest {
            request_id: request_id.clone(),
            request,
        };
        if let Err(error) = self.write(&message).await {
            lock(&self.pending).remove(&request_id);
            return Err(error);
        }
        match tokio::time::timeout(CONTROL_TIMEOUT, receiver).await {
            Ok(Ok(ControlResponse::Success { response, .. })) => Ok(response),
            Ok(Ok(ControlResponse::Error { error, .. })) => {
                Err(ClaudeCodeError::ControlFailed { subtype, error })
            }
            Ok(Err(_)) => {
                // Stdout closed; let stderr finish so the error explains why.
                let mut drained = self.stderr_drained.clone();
                let _ = tokio::time::timeout(STDERR_DRAIN_TIMEOUT, drained.wait_for(|done| *done))
                    .await;
                Err(self.closed())
            }
            Err(_) => {
                lock(&self.pending).remove(&request_id);
                Err(ClaudeCodeError::ControlTimedOut { subtype })
            }
        }
    }

    fn closed(&self) -> ClaudeCodeError {
        let tail = lock(&self.stderr_tail);
        ClaudeCodeError::SessionClosed {
            stderr: tail.iter().cloned().collect::<Vec<_>>().join("\n"),
        }
    }

    /// Answers a host request Azel does not handle, so Claude Code stops waiting.
    /// The reader calls this, so it queues the answer without waiting for it.
    fn decline(&self, request_id: String, subtype: &str) {
        let response = HostResponse::Error {
            request_id,
            error: format!("Azel does not support the `{subtype}` request"),
        };
        let queued = encode(&InputMessage::ControlResponse { response }).and_then(|line| {
            let (written, _) = oneshot::channel();
            self.writer
                .send(WriterCommand::Line { line, written })
                .map_err(|_| self.closed())
        });
        if let Err(error) = queued {
            tracing::debug!("could not decline a Claude Code request: {error}");
        }
    }
}

fn encode(message: &InputMessage) -> Result<String, ClaudeCodeError> {
    let mut line = message
        .to_line()
        .map_err(|error| ClaudeCodeError::Protocol(error.to_string()))?;
    line.push('\n');
    Ok(line)
}

/// Work for the task that owns Claude Code's stdin.
enum WriterCommand {
    /// Write a line; `written` reports whether it reached the pipe.
    Line {
        line: String,
        written: oneshot::Sender<bool>,
    },
    /// Close stdin so Claude Code finishes and exits.
    Close,
}

async fn write_stdin(mut stdin: ChildStdin, mut commands: mpsc::UnboundedReceiver<WriterCommand>) {
    while let Some(command) = commands.recv().await {
        let WriterCommand::Line { line, written } = command else {
            break;
        };
        let result = async {
            stdin.write_all(line.as_bytes()).await?;
            stdin.flush().await
        }
        .await;
        if let Err(error) = &result {
            tracing::debug!("Claude Code stopped reading its input: {error}");
        }
        // The sender may have stopped waiting; the outcome is logged above.
        let _ = written.send(result.is_ok());
        if result.is_err() {
            break;
        }
    }
    // Dropping stdin here closes the pipe.
}

async fn read_stdout(
    stdout: tokio::process::ChildStdout,
    connection: Connection,
    sender: mpsc::UnboundedSender<OutputMessage>,
) {
    let mut lines = BufReader::new(stdout).lines();
    while let Ok(Some(line)) = lines.next_line().await {
        if line.trim().is_empty() {
            continue;
        }
        let message = match OutputMessage::parse_line(&line) {
            Ok(message) => message,
            Err(error) => {
                tracing::warn!("ignoring non-JSON Claude Code output: {error}");
                continue;
            }
        };
        match &message {
            OutputMessage::ControlResponse(response) => {
                let waiting = lock(&connection.pending).remove(response.request_id());
                if let Some(waiting) = waiting {
                    // The requester may have timed out and stopped listening.
                    let _ = waiting.send(response.clone());
                }
                continue;
            }
            OutputMessage::ControlRequest(InboundControlRequest {
                request_id,
                request: HostRequest::Other { subtype, .. },
            }) => connection.decline(request_id.clone(), subtype),
            OutputMessage::Unrecognized(unrecognized)
                if unrecognized.kind == "control_request"
                    && matches!(unrecognized.reason, UnrecognizedReason::Malformed(_)) =>
            {
                if let Some(request_id) = unrecognized
                    .raw
                    .get("request_id")
                    .and_then(serde_json::Value::as_str)
                {
                    connection.decline(request_id.to_string(), "malformed control");
                }
            }
            _ => {}
        }
        if sender.send(message).is_err() {
            break;
        }
    }
    // Dropping the senders fails every request still waiting for a reply.
    lock(&connection.pending).clear();
}

async fn read_stderr(
    stderr: tokio::process::ChildStderr,
    tail: Arc<Mutex<VecDeque<String>>>,
    drained: watch::Sender<bool>,
) {
    let mut lines = BufReader::new(stderr).lines();
    while let Ok(Some(line)) = lines.next_line().await {
        tracing::debug!(target: "azel_claude_code::stderr", "{line}");
        let mut tail = lock(&tail);
        if tail.len() == STDERR_TAIL_LINES {
            tail.pop_front();
        }
        tail.push_back(line);
    }
    drained.send_replace(true);
}

/// Locks a mutex whose data stays consistent even if a holder panicked.
fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

#[cfg(test)]
#[path = "session_tests.rs"]
mod tests;
