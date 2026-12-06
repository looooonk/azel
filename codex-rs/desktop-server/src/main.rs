//! Local newline-delimited JSON-RPC service for Azel's desktop clients.
//! Codex sessions use codex app-server directly. This process owns Claude
//! sessions and the shared project catalog, and exits when its client closes stdin.

mod claude;
mod projects;
mod queue;

use anyhow::Context;
use anyhow::Result;
use azel_claude_bridge::ClaudeHost;
use azel_claude_bridge::HostEvent;
use codex_app_server_protocol::JSONRPCMessage;
use codex_app_server_protocol::ServerNotification;
use codex_utils_absolute_path::AbsolutePathBuf;
use projects::Projects;
use serde_json::Value;
use serde_json::json;
use std::fmt;
use std::sync::Arc;
use tokio::io::AsyncBufReadExt;
use tokio::io::AsyncWriteExt;
use tokio::io::BufReader;
use tokio::sync::mpsc;
use tokio::task::JoinSet;

#[derive(Debug)]
struct UnknownMethod(String);

impl fmt::Display for UnknownMethod {
    fn fmt(&self, fmt: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(fmt, "unknown method {}", self.0)
    }
}

impl std::error::Error for UnknownMethod {}

fn string<'a>(params: &'a Value, field: &str) -> Result<&'a str> {
    params[field]
        .as_str()
        .with_context(|| format!("expected a string for {field}"))
}

struct Runtime {
    claude: ClaudeHost,
    cwd: AbsolutePathBuf,
    projects: Projects,
}

impl Runtime {
    async fn handle(&self, message: JSONRPCMessage) -> Option<Value> {
        match message {
            JSONRPCMessage::Request(req) => {
                let params = req.params.unwrap_or_else(|| json!({}));
                let method = req.method.as_str();
                let result = match method {
                    "initialize" => Ok(
                        json!({"userAgent": "azel-desktop-server", "serverInfo": {"name": "azel-desktop-server", "version": env!("CARGO_PKG_VERSION")}}),
                    ),
                    _ if method.starts_with("project/") => {
                        self.projects.request(method, params).await
                    }
                    _ if method == "turn/steer" || method.starts_with("thread/queue/") => {
                        queue::request(&self.claude, method, params).await
                    }
                    _ => claude::request(&self.claude, &self.cwd, method, params).await,
                };
                Some(match result {
                    Ok(result) => json!({"id":req.id, "result":result}),
                    Err(error) => {
                        let code = if error.is::<UnknownMethod>() {
                            -32601
                        } else if error.is::<serde_json::Error>() {
                            -32602
                        } else {
                            -32000
                        };
                        json!({"id": req.id, "error":{"code": code, "message":format!("{error:#}")}})
                    }
                })
            }
            JSONRPCMessage::Response(reply) => {
                if let Err(error) = self.claude.resolve(&reply.id, reply.result).await {
                    // A malformed decision must release the tool that was waiting.
                    let _ = self
                        .claude
                        .reject(&reply.id, format!("Invalid approval response: {error}"))
                        .await;
                }
                None
            }
            JSONRPCMessage::Error(reply) => {
                let _ = self.claude.reject(&reply.id, reply.error.message).await;
                None
            }
            JSONRPCMessage::Notification(_) => None,
        }
    }
}

async fn serve(
    runtime: Arc<Runtime>,
    mut events: mpsc::UnboundedReceiver<HostEvent>,
) -> Result<()> {
    let mut lines = BufReader::new(tokio::io::stdin()).lines();
    let mut output = tokio::io::stdout();
    let mut requests = JoinSet::new();
    let mut input_closed = false;
    while !input_closed || !requests.is_empty() {
        let outgoing = tokio::select! {
            line = lines.next_line(), if !input_closed => {
                let Some(line) = line? else { input_closed = true; continue; };
                match serde_json::from_str(&line) {
                    Ok(message) => {
                        let runtime = runtime.clone();
                        requests.spawn(async move { runtime.handle(message).await });
                        None
                    }
                    Err(error) => {
                        let code = if error.is_data() { -32600 } else { -32700 };
                        Some(json!({"id":null,"error":{"code":code,"message":error.to_string()}}))
                    }
                }
            }
            Some(answer) = requests.join_next(), if !requests.is_empty() => answer?,
            Some(event) = events.recv() => match event {
                HostEvent::Notification(event) => {
                    if let ServerNotification::AccountRateLimitsUpdated(update) = event.as_ref() {
                        runtime.claude.note_rate_limits(&update.rate_limits);
                    }
                    Some(serde_json::to_value(event)?)
                }
                HostEvent::Request(request) => Some(serde_json::to_value(request)?),
            }
        };
        if let Some(message) = outgoing {
            let mut line = serde_json::to_vec(&message)?;
            line.push(b'\n');
            output.write_all(&line).await?;
            output.flush().await?;
        }
    }
    Ok(())
}

#[tokio::main]
async fn main() -> Result<()> {
    let home = codex_utils_home_dir::find_codex_home()?;
    let (claude, events) = ClaudeHost::new(&home.join("azel"));
    let runtime = Arc::new(Runtime {
        claude: claude.clone(),
        cwd: AbsolutePathBuf::current_dir()?,
        projects: Projects::new(home.as_path()),
    });
    let result = serve(runtime, events).await;
    claude.shutdown().await;
    result
}
