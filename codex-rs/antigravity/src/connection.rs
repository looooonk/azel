//! JSON-RPC 2.0 over newline-delimited stdio, as ACP uses it.
//!
//! One task reads the agent's output in order. It completes Azel's pending
//! requests and passes the agent's notifications and requests to a
//! [`Handler`] on that same task, so everything the agent sent before a
//! response, such as the history `session/load` replays, has been handled by
//! the time that response's caller resumes. Another task writes, so callers
//! never hold a lock across an await.

use crate::error::AntigravityError;
use crate::error::RpcError;
use crate::protocol::RequestPermission;
use crate::protocol::SessionNotification;
use crate::protocol::method;
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::Value;
use serde_json::json;
use std::collections::HashMap;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::AtomicI64;
use std::sync::atomic::Ordering;
use tokio::io::AsyncBufReadExt;
use tokio::io::AsyncRead;
use tokio::io::AsyncWrite;
use tokio::io::AsyncWriteExt;
use tokio::io::BufReader;
use tokio::sync::mpsc;
use tokio::sync::oneshot;

/// The ID of a request the agent sent, a number or a string.
pub type RpcRequestId = Value;

/// What the agent sent that is not an answer to Azel.
#[derive(Debug, Clone, PartialEq)]
pub enum Incoming {
    Update(SessionNotification),
    /// The agent waits for an answer, sent with
    /// [`crate::AcpClient::respond_permission`].
    Permission {
        id: RpcRequestId,
        request: RequestPermission,
    },
    /// The agent's output ended; nothing more will arrive.
    Closed,
}

/// Receives what the agent sends, on the task that reads it. It must not
/// block.
pub type Handler = Arc<dyn Fn(Incoming) + Send + Sync>;

type Reply = Result<Value, RpcError>;

#[derive(Default)]
struct Pending {
    waiting: HashMap<i64, oneshot::Sender<Reply>>,
    closed: bool,
}

pub(crate) struct Connection {
    lines: mpsc::UnboundedSender<String>,
    pending: Arc<Mutex<Pending>>,
    next_id: AtomicI64,
}

/// A request on its way, whose answer has not arrived yet.
pub(crate) struct Sent {
    method: String,
    receiver: oneshot::Receiver<Reply>,
}

impl Sent {
    /// Waits for the agent's answer.
    pub(crate) async fn answer<R: DeserializeOwned>(self) -> Result<R, AntigravityError> {
        match self.receiver.await {
            Ok(Ok(value)) => serde_json::from_value(value)
                .map_err(|error| AntigravityError::Protocol(format!("{}: {error}", self.method))),
            Ok(Err(error)) => Err(AntigravityError::Rpc(error)),
            Err(_) => Err(AntigravityError::Closed { stderr: None }),
        }
    }
}

impl Connection {
    /// Starts reading and writing. Call within a Tokio runtime.
    pub(crate) fn start<R, W>(reader: R, writer: W, handler: Handler) -> Self
    where
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
    {
        let (lines, outgoing) = mpsc::unbounded_channel();
        let pending = Arc::new(Mutex::new(Pending::default()));
        tokio::spawn(write_lines(writer, outgoing, pending.clone()));
        tokio::spawn(read_lines(reader, lines.clone(), pending.clone(), handler));
        Self {
            lines,
            pending,
            next_id: AtomicI64::new(1),
        }
    }

    pub(crate) fn is_closed(&self) -> bool {
        lock(&self.pending).closed
    }

    /// Sends a request and waits for its answer.
    pub(crate) async fn request<P, R>(
        &self,
        method: &str,
        params: &P,
    ) -> Result<R, AntigravityError>
    where
        P: Serialize + ?Sized,
        R: DeserializeOwned,
    {
        self.send(method, params)?.answer().await
    }

    /// Sends a request now and returns its answer to await later, so
    /// whatever is sent next reaches the agent after it.
    pub(crate) fn send<P>(&self, method: &str, params: &P) -> Result<Sent, AntigravityError>
    where
        P: Serialize + ?Sized,
    {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let (sender, receiver) = oneshot::channel();
        {
            let mut pending = lock(&self.pending);
            if pending.closed {
                return Err(AntigravityError::Closed { stderr: None });
            }
            pending.waiting.insert(id, sender);
        }
        let message = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
        if self.lines.send(message.to_string()).is_err() {
            lock(&self.pending).waiting.remove(&id);
            return Err(AntigravityError::Closed { stderr: None });
        }
        Ok(Sent {
            method: method.to_string(),
            receiver,
        })
    }

    /// Sends a notification, which has no answer.
    pub(crate) fn notify<P>(&self, method: &str, params: &P) -> Result<(), AntigravityError>
    where
        P: Serialize + ?Sized,
    {
        let message = json!({"jsonrpc": "2.0", "method": method, "params": params});
        self.lines
            .send(message.to_string())
            .map_err(|_| AntigravityError::Closed { stderr: None })
    }

    /// Answers a request the agent sent.
    pub(crate) fn respond(&self, id: &RpcRequestId, result: Value) -> Result<(), AntigravityError> {
        let message = json!({"jsonrpc": "2.0", "id": id, "result": result});
        self.lines
            .send(message.to_string())
            .map_err(|_| AntigravityError::Closed { stderr: None })
    }
}

async fn write_lines<W>(
    mut writer: W,
    mut outgoing: mpsc::UnboundedReceiver<String>,
    pending: Arc<Mutex<Pending>>,
) where
    W: AsyncWrite + Send + Unpin,
{
    while let Some(mut line) = outgoing.recv().await {
        line.push('\n');
        let written = async {
            writer.write_all(line.as_bytes()).await?;
            writer.flush().await
        };
        if let Err(error) = written.await {
            tracing::debug!("could not write to Antigravity: {error}");
            close(&pending);
            return;
        }
    }
}

async fn read_lines<R>(
    reader: R,
    lines: mpsc::UnboundedSender<String>,
    pending: Arc<Mutex<Pending>>,
    handler: Handler,
) where
    R: AsyncRead + Send + Unpin,
{
    let mut reader = BufReader::new(reader).lines();
    loop {
        match reader.next_line().await {
            Ok(Some(line)) if line.trim().is_empty() => {}
            Ok(Some(line)) => match serde_json::from_str::<Value>(&line) {
                Ok(message) => dispatch(message, &lines, &pending, &handler),
                Err(error) => tracing::debug!("ignoring unreadable Antigravity output: {error}"),
            },
            Ok(None) => break,
            Err(error) => {
                tracing::debug!("could not read from Antigravity: {error}");
                break;
            }
        }
    }
    close(&pending);
    handler(Incoming::Closed);
}

fn dispatch(
    mut message: Value,
    lines: &mpsc::UnboundedSender<String>,
    pending: &Mutex<Pending>,
    handler: &Handler,
) {
    let method = message
        .get("method")
        .and_then(Value::as_str)
        .map(str::to_string);
    let id = message.get_mut("id").map(Value::take);
    let params = message
        .get_mut("params")
        .map(Value::take)
        .unwrap_or(Value::Null);
    match (method, id) {
        (Some(method), Some(id)) => {
            let request = (method == method::SESSION_REQUEST_PERMISSION)
                .then(|| serde_json::from_value::<RequestPermission>(params))
                .and_then(Result::ok);
            match request {
                Some(request) => handler(Incoming::Permission { id, request }),
                // Every request gets an answer; Azel implements only this one.
                None => {
                    let reply = json!({"jsonrpc": "2.0", "id": id, "error": {
                        "code": -32601,
                        "message": format!("Azel does not implement {method}"),
                    }});
                    let _ = lines.send(reply.to_string());
                }
            }
        }
        (Some(method), None) => {
            if method == method::SESSION_UPDATE
                && let Some(notification) = SessionNotification::from_params(params)
            {
                handler(Incoming::Update(notification));
            }
        }
        (None, Some(id)) => {
            let Some(id) = id.as_i64() else {
                return;
            };
            let reply = match message.get_mut("error").map(Value::take) {
                Some(error) => Err(RpcError {
                    code: error
                        .get("code")
                        .and_then(Value::as_i64)
                        .unwrap_or_default(),
                    message: error
                        .get("message")
                        .and_then(Value::as_str)
                        .unwrap_or_default()
                        .to_string(),
                    data: error.get("data").cloned(),
                }),
                None => Ok(message
                    .get_mut("result")
                    .map(Value::take)
                    .unwrap_or(Value::Null)),
            };
            if let Some(waiting) = lock(pending).waiting.remove(&id) {
                let _ = waiting.send(reply);
            }
        }
        (None, None) => {}
    }
}

/// Fails every request still waiting; later ones fail at once.
fn close(pending: &Mutex<Pending>) {
    let mut pending = lock(pending);
    pending.closed = true;
    pending.waiting.clear();
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

#[cfg(test)]
#[path = "connection_tests.rs"]
mod tests;
