//! An `agy acp` process and the ACP requests Azel sends it.

use crate::binary::AntigravityBinary;
use crate::connection::Connection;
use crate::connection::Handler;
use crate::connection::RpcRequestId;
use crate::error::AntigravityError;
use crate::protocol::ClientCapabilities;
use crate::protocol::ConfigOption;
use crate::protocol::ContentBlock;
use crate::protocol::Implementation;
use crate::protocol::InitializeRequest;
use crate::protocol::InitializeResponse;
use crate::protocol::ListSessionsRequest;
use crate::protocol::ListSessionsResponse;
use crate::protocol::PROTOCOL_VERSION;
use crate::protocol::PermissionOutcome;
use crate::protocol::PromptRequest;
use crate::protocol::PromptResponse;
use crate::protocol::SessionInfo;
use crate::protocol::SessionModels;
use crate::protocol::SessionRequest;
use crate::protocol::SessionResponse;
use crate::protocol::SetConfigOptionRequest;
use crate::protocol::SetConfigOptionResponse;
use crate::protocol::method;
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::Value;
use serde_json::json;
use std::collections::VecDeque;
use std::path::Path;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::Arc;
use std::sync::Mutex;
use std::time::Duration;
use tokio::io::AsyncBufReadExt;
use tokio::io::AsyncRead;
use tokio::io::AsyncWrite;
use tokio::io::BufReader;

/// The name Azel gives itself in `initialize`.
pub const CLIENT_NAME: &str = "azel";

/// The end of a prompt's turn, from [`AcpClient::send_prompt`].
pub type PromptFuture = std::pin::Pin<
    Box<dyn std::future::Future<Output = Result<PromptResponse, AntigravityError>> + Send>,
>;
const CLIENT_TITLE: &str = "Azel";

/// How long a request other than a prompt may take. Loading a long
/// conversation replays all of it, so this is generous.
const REQUEST_TIMEOUT: Duration = Duration::from_secs(120);
/// How many lines of `agy`'s standard error are kept for error messages.
const STDERR_LINES: usize = 20;
/// How long `agy` gets to exit after its input closes.
const EXIT_GRACE: Duration = Duration::from_secs(3);
/// How long a closed error waits for the last of `agy`'s standard error.
const STDERR_GRACE: Duration = Duration::from_millis(500);

/// A session as the agent set it up: its ID and settings.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct SessionSetup {
    pub session_id: String,
    pub config_options: Vec<ConfigOption>,
    pub models: Option<SessionModels>,
    pub current_mode: Option<String>,
    /// The account's plan, such as "Google AI Pro", when Antigravity says.
    pub plan: Option<String>,
}

impl SessionSetup {
    fn from_response(
        response: SessionResponse,
        session_id: Option<&str>,
    ) -> Result<Self, AntigravityError> {
        let session_id = response
            .session_id
            .or_else(|| session_id.map(str::to_string))
            .ok_or_else(|| AntigravityError::Protocol("a session without an ID".to_string()))?;
        let plan = response
            .meta
            .as_ref()
            .and_then(|meta| meta.pointer("/antigravity/tier/name"))
            .and_then(Value::as_str)
            .map(str::to_string);
        Ok(Self {
            session_id,
            config_options: response.config_options,
            models: response.models,
            current_mode: response.modes.and_then(|modes| modes.current_mode_id),
            plan,
        })
    }
}

/// Tool approval policy fixed at ACP process launch.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ToolPermissions {
    Configured,
    FullAccess,
}

/// A running `agy acp` server. Dropping it stops the process.
pub struct AcpClient {
    agent_server: Option<Value>,
    connection: Connection,
    child: Mutex<Option<tokio::process::Child>>,
    stderr: Arc<Mutex<VecDeque<String>>>,
    /// Reads `agy`'s standard error until it closes.
    stderr_reader: Mutex<Option<tokio::task::JoinHandle<()>>>,
    info: InitializeResponse,
}

impl AcpClient {
    /// Register the editor-provided MCP server for sessions on this dedicated connection.
    #[must_use]
    pub fn with_agent_server(mut self, server: Value) -> Self {
        self.agent_server = Some(server);
        self
    }

    /// Starts `agy acp` in `cwd` and completes the ACP handshake. The process
    /// inherits Azel's environment unchanged, so Antigravity's own sign-in
    /// and settings apply.
    ///
    /// # Errors
    ///
    /// Fails when the process cannot start or the handshake fails.
    pub async fn spawn(
        binary: &AntigravityBinary,
        cwd: &Path,
        permissions: ToolPermissions,
        handler: Handler,
    ) -> Result<Self, AntigravityError> {
        let mut command = tokio::process::Command::new(binary.path());
        command.arg("acp");
        // A shared worker can retain stale history when a chat switches back to this process.
        if binary.session_workers {
            command.arg("--process-per-session");
        }
        if permissions == ToolPermissions::FullAccess {
            if !binary.session_workers || !binary.skip_permissions {
                return Err(AntigravityError::NoFullAccess {
                    version: binary.version().to_string(),
                });
            }
            command.arg("--dangerously-skip-permissions");
        }
        command
            .current_dir(cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        let mut child = command.spawn().map_err(|source| AntigravityError::Spawn {
            path: binary.path().to_path_buf(),
            source,
        })?;
        let (Some(stdin), Some(stdout), Some(stderr)) =
            (child.stdin.take(), child.stdout.take(), child.stderr.take())
        else {
            return Err(AntigravityError::Protocol("agy has no stdio".to_string()));
        };
        let tail = Arc::new(Mutex::new(VecDeque::new()));
        let reader = tokio::spawn(keep_stderr(stderr, tail.clone()));
        let client = Self::start(stdout, stdin, handler, Some(child), tail);
        *lock(&client.stderr_reader) = Some(reader);
        client.handshake().await
    }

    /// Completes the handshake over an existing transport, such as a test's
    /// in-memory pipe.
    ///
    /// # Errors
    ///
    /// Fails when the handshake fails.
    pub async fn connect<R, W>(
        reader: R,
        writer: W,
        handler: Handler,
    ) -> Result<Self, AntigravityError>
    where
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
    {
        Self::start(reader, writer, handler, None, Arc::default())
            .handshake()
            .await
    }

    fn start<R, W>(
        reader: R,
        writer: W,
        handler: Handler,
        child: Option<tokio::process::Child>,
        stderr: Arc<Mutex<VecDeque<String>>>,
    ) -> Self
    where
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
    {
        Self {
            connection: Connection::start(reader, writer, handler),
            child: Mutex::new(child),
            stderr,
            stderr_reader: Mutex::new(None),
            info: InitializeResponse::default(),
            agent_server: None,
        }
    }

    async fn handshake(mut self) -> Result<Self, AntigravityError> {
        let request = InitializeRequest {
            protocol_version: PROTOCOL_VERSION,
            client_capabilities: ClientCapabilities::default(),
            client_info: Implementation {
                name: CLIENT_NAME.to_string(),
                title: Some(CLIENT_TITLE.to_string()),
                version: env!("CARGO_PKG_VERSION").to_string(),
            },
        };
        let info: InitializeResponse = self.call(method::INITIALIZE, &request).await?;
        if info.protocol_version != PROTOCOL_VERSION {
            return Err(AntigravityError::Protocol(format!(
                "Antigravity speaks ACP version {}, and Azel speaks version {PROTOCOL_VERSION}",
                info.protocol_version
            )));
        }
        self.info = info;
        Ok(self)
    }

    /// What the agent said about itself in the handshake.
    pub fn info(&self) -> &InitializeResponse {
        &self.info
    }

    /// Whether the agent's process is gone.
    pub fn is_closed(&self) -> bool {
        self.connection.is_closed()
    }

    /// Starts a new conversation working in `cwd`.
    ///
    /// # Errors
    ///
    /// Fails when Antigravity cannot start one, such as before sign-in.
    pub async fn new_session(
        &self,
        cwd: &Path,
        additional_dirs: &[PathBuf],
    ) -> Result<SessionSetup, AntigravityError> {
        let request = self.session_request(None, cwd, additional_dirs);
        let response = self.call(method::SESSION_NEW, &request).await?;
        SessionSetup::from_response(response, None)
    }

    /// Copies a session through the turn containing an ACP message, or through
    /// its current end when no message is specified.
    ///
    /// # Errors
    ///
    /// Fails if this agent does not support forking or rejects the boundary.
    pub async fn fork_session(
        &self,
        session_id: &str,
        cwd: &Path,
        additional_dirs: &[PathBuf],
        message_id: Option<&str>,
    ) -> Result<SessionSetup, AntigravityError> {
        if self
            .info
            .agent_capabilities
            .session_capabilities
            .fork
            .is_none()
        {
            return Err(AntigravityError::Protocol(
                "Update agy to fork conversations.".into(),
            ));
        }
        let mut request = json!(self.session_request(Some(session_id), cwd, additional_dirs));
        if let Some(id) = message_id {
            // agy ignores a dotted key and would silently copy the entire conversation.
            request["_meta"] = json!({"jetbrains": {"air": {"fork": {"messageId": id}}}});
        }
        let response = self.call(method::SESSION_FORK, &request).await?;
        SessionSetup::from_response(response, None)
    }

    /// Opens a stored conversation. Antigravity replays its history as
    /// session updates before this returns.
    ///
    /// # Errors
    ///
    /// Fails when the conversation is unknown or cannot be loaded.
    pub async fn load_session(
        &self,
        session_id: &str,
        cwd: &Path,
        additional_dirs: &[PathBuf],
    ) -> Result<SessionSetup, AntigravityError> {
        let request = self.session_request(Some(session_id), cwd, additional_dirs);
        let response = self.call(method::SESSION_LOAD, &request).await?;
        SessionSetup::from_response(response, Some(session_id))
    }

    /// Reopens a stored conversation without replaying its history.
    ///
    /// # Errors
    ///
    /// Fails when the conversation is unknown or cannot be resumed.
    pub async fn resume_session(
        &self,
        session_id: &str,
        cwd: &Path,
        additional_dirs: &[PathBuf],
    ) -> Result<SessionSetup, AntigravityError> {
        let request = self.session_request(Some(session_id), cwd, additional_dirs);
        let response = self.call(method::SESSION_RESUME, &request).await?;
        SessionSetup::from_response(response, Some(session_id))
    }

    /// Every stored conversation, following the agent's pages.
    ///
    /// # Errors
    ///
    /// Fails when Antigravity cannot list them.
    pub async fn list_sessions(&self) -> Result<Vec<SessionInfo>, AntigravityError> {
        let mut sessions = Vec::new();
        let mut cursor = None;
        loop {
            let request = ListSessionsRequest { cursor };
            let page: ListSessionsResponse = self.call(method::SESSION_LIST, &request).await?;
            sessions.extend(page.sessions);
            match page.next_cursor {
                Some(next) if !next.is_empty() => cursor = Some(next),
                _ => return Ok(sessions),
            }
        }
    }

    /// Frees the agent's resources for a conversation; it stays stored.
    ///
    /// # Errors
    ///
    /// Fails when Antigravity rejects the request.
    pub async fn close_session(&self, session_id: &str) -> Result<(), AntigravityError> {
        let _: Value = self
            .call(method::SESSION_CLOSE, &json!({"sessionId": session_id}))
            .await?;
        Ok(())
    }

    /// Sends a prompt and waits until the turn it starts ends.
    ///
    /// # Errors
    ///
    /// Fails when the turn fails, such as for quota, or the process exits.
    pub async fn prompt(
        &self,
        session_id: &str,
        prompt: Vec<ContentBlock>,
    ) -> Result<PromptResponse, AntigravityError> {
        let sent = match self.send_prompt_request(session_id, prompt) {
            Ok(sent) => sent,
            Err(error) => return Err(self.with_stderr(error).await),
        };
        match sent.answer().await {
            Ok(response) => Ok(response),
            Err(error) => Err(self.with_stderr(error).await),
        }
    }

    /// Sends a prompt now and returns the end of its turn to await later.
    /// Anything sent afterwards, such as `session/cancel`, reaches the agent
    /// after the prompt.
    ///
    /// # Errors
    ///
    /// Fails at once when the process is gone; the returned future fails
    /// as [`AcpClient::prompt`] does.
    pub fn send_prompt(
        self: &Arc<Self>,
        session_id: &str,
        prompt: Vec<ContentBlock>,
    ) -> Result<PromptFuture, AntigravityError> {
        let sent = self.send_prompt_request(session_id, prompt)?;
        let client = self.clone();
        Ok(Box::pin(async move {
            match sent.answer().await {
                Ok(response) => Ok(response),
                Err(error) => Err(client.with_stderr(error).await),
            }
        }))
    }

    fn send_prompt_request(
        &self,
        session_id: &str,
        prompt: Vec<ContentBlock>,
    ) -> Result<crate::connection::Sent, AntigravityError> {
        let request = PromptRequest {
            session_id: session_id.to_string(),
            prompt,
        };
        self.connection.send(method::SESSION_PROMPT, &request)
    }

    /// Asks the agent to stop the running turn. The turn's prompt then ends
    /// with the `cancelled` stop reason.
    ///
    /// # Errors
    ///
    /// Fails when the process is gone.
    pub fn cancel(&self, session_id: &str) -> Result<(), AntigravityError> {
        self.connection
            .notify(method::SESSION_CANCEL, &json!({"sessionId": session_id}))
    }

    /// Changes a session setting and returns every setting as the agent now
    /// has it, which shows what it accepted.
    ///
    /// # Errors
    ///
    /// Fails when the agent rejects the value.
    pub async fn set_config_option(
        &self,
        session_id: &str,
        config_id: &str,
        value: &str,
    ) -> Result<Vec<ConfigOption>, AntigravityError> {
        let request = SetConfigOptionRequest {
            session_id: session_id.to_string(),
            config_id: config_id.to_string(),
            value: value.to_string(),
        };
        let response: SetConfigOptionResponse = self
            .call(method::SESSION_SET_CONFIG_OPTION, &request)
            .await?;
        Ok(response.config_options)
    }

    /// Answers a `session/request_permission` request.
    ///
    /// # Errors
    ///
    /// Fails when the process is gone.
    pub fn respond_permission(
        &self,
        request_id: &RpcRequestId,
        outcome: &PermissionOutcome,
    ) -> Result<(), AntigravityError> {
        self.connection.respond(request_id, outcome.to_result())
    }

    /// Ends the process: closes its input, then stops it if it lingers.
    pub async fn shutdown(&self) {
        let child = lock(&self.child).take();
        let Some(mut child) = child else {
            return;
        };
        drop(child.stdin.take());
        if tokio::time::timeout(EXIT_GRACE, child.wait())
            .await
            .is_err()
        {
            let _ = child.kill().await;
        }
    }

    fn session_request(
        &self,
        session_id: Option<&str>,
        cwd: &Path,
        additional_dirs: &[PathBuf],
    ) -> SessionRequest {
        // Directories beyond the working one are sent only to an agent that
        // accepts them.
        let accepts_dirs = self
            .info
            .agent_capabilities
            .session_capabilities
            .additional_directories
            .is_some();
        SessionRequest {
            session_id: session_id.map(str::to_string),
            cwd: cwd.to_string_lossy().into_owned(),
            additional_directories: if accepts_dirs {
                additional_dirs
                    .iter()
                    .map(|dir| dir.to_string_lossy().into_owned())
                    .collect()
            } else {
                Vec::new()
            },
            mcp_servers: self.agent_server.iter().cloned().collect(),
        }
    }

    async fn call<P, R>(&self, method: &str, params: &P) -> Result<R, AntigravityError>
    where
        P: Serialize + ?Sized,
        R: DeserializeOwned,
    {
        let result = tokio::time::timeout(REQUEST_TIMEOUT, self.connection.request(method, params))
            .await
            .unwrap_or_else(|_| {
                Err(AntigravityError::Protocol(format!(
                    "{method} did not answer within {} seconds",
                    REQUEST_TIMEOUT.as_secs()
                )))
            });
        match result {
            Ok(response) => Ok(response),
            Err(error) => Err(self.with_stderr(error).await),
        }
    }

    /// Adds what `agy` last printed to its standard error to a closed error.
    async fn with_stderr(&self, error: AntigravityError) -> AntigravityError {
        match error {
            AntigravityError::Closed { stderr: None } => {
                let reader = lock(&self.stderr_reader).take();
                if let Some(reader) = reader {
                    let _ = tokio::time::timeout(STDERR_GRACE, reader).await;
                }
                let tail = lock(&self.stderr)
                    .iter()
                    .cloned()
                    .collect::<Vec<_>>()
                    .join("\n");
                AntigravityError::Closed {
                    stderr: (!tail.trim().is_empty()).then_some(tail),
                }
            }
            error => error,
        }
    }
}

async fn keep_stderr(stderr: tokio::process::ChildStderr, tail: Arc<Mutex<VecDeque<String>>>) {
    let mut lines = BufReader::new(stderr).lines();
    while let Ok(Some(line)) = lines.next_line().await {
        tracing::debug!(target: "azel_antigravity::agy", "{line}");
        let mut tail = lock(&tail);
        if tail.len() == STDERR_LINES {
            tail.pop_front();
        }
        tail.push_back(line);
    }
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

#[cfg(test)]
#[path = "client_tests.rs"]
mod tests;
