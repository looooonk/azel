//! Local newline-delimited JSON-RPC service for Azel's desktop clients.
//! Codex sessions use codex app-server directly. This process owns the
//! sessions of one bridged harness, Claude Code by default or Antigravity
//! when started as `azel-desktop-server antigravity`, and the shared project
//! catalog. It exits when its client closes stdin.

#[cfg(unix)]
mod agent_tools;
mod antigravity;
mod claude;
mod limits;
mod paging;
mod projects;
mod queue;
mod statistics;

use anyhow::Context;
use anyhow::Result;
use anyhow::bail;
use azel_antigravity_bridge::AntigravityHost;
use azel_claude_bridge::ClaudeHost;
use codex_app_server_protocol::JSONRPCMessage;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ServerRequest;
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

/// The bridged harness this process serves.
enum Host {
    Claude(ClaudeHost),
    Antigravity(AntigravityHost),
}

impl Host {
    async fn shutdown(&self) {
        match self {
            Self::Claude(host) => host.shutdown().await,
            Self::Antigravity(host) => host.shutdown().await,
        }
    }
}

/// What the harness reports, before it is sent to the client.
enum Events {
    Claude {
        host: ClaudeHost,
        events: mpsc::UnboundedReceiver<azel_claude_bridge::HostEvent>,
    },
    Antigravity(mpsc::UnboundedReceiver<azel_antigravity_bridge::HostEvent>),
}

impl Events {
    /// The next message for the client, or `None` once the harness is gone.
    async fn next(&mut self, runtime: &Runtime) -> Option<Result<Value>> {
        let value = match self {
            Self::Claude { host, events } => match events.recv().await? {
                azel_claude_bridge::HostEvent::Notification(event) => {
                    if let ServerNotification::AccountRateLimitsUpdated(update) = event.as_ref() {
                        host.note_rate_limits(&update.rate_limits);
                    }
                    serde_json::to_value(event)
                }
                azel_claude_bridge::HostEvent::Request(request) => runtime.encode_request(&request),
            },
            Self::Antigravity(events) => match events.recv().await? {
                azel_antigravity_bridge::HostEvent::Notification(event) => {
                    serde_json::to_value(event)
                }
                azel_antigravity_bridge::HostEvent::Request(request) => {
                    runtime.encode_request(&request)
                }
            },
        };
        Some(value.map_err(Into::into))
    }
}

struct Runtime {
    host: Host,
    agent_child: bool,
    cwd: AbsolutePathBuf,
    projects: Projects,
}

impl Runtime {
    // The standard approval card sometimes carries only a title or a path.
    // Include exact arguments only on a managed child's private connection.
    fn encode_request(&self, request: &ServerRequest) -> serde_json::Result<Value> {
        let mut packet = serde_json::to_value(request)?;
        if self.agent_child {
            let tool = match &self.host {
                Host::Claude(host) => host.reviewable_tool(request.id()),
                Host::Antigravity(host) => host.reviewable_tool(request.id()),
            };
            // The app keeps reviews over 8 KiB with the user. Avoid
            // duplicating large writes in the private transport envelope.
            if let Some((name, input)) = tool
                && serde_json::to_vec(&input)?.len() <= 8 * 1024
            {
                packet["params"]["azelTool"] = json!({"name":name, "input":input});
            }
        }
        Ok(packet)
    }

    async fn handle(&self, message: JSONRPCMessage) -> Option<Value> {
        match message {
            JSONRPCMessage::Request(req) => {
                let params = req.params.unwrap_or_else(|| json!({}));
                let method = req.method.as_str();
                let result = match method {
                    "initialize" => Ok(
                        json!({"userAgent": "azel-desktop-server", "serverInfo": {"name": "azel-desktop-server", "version": env!("CARGO_PKG_VERSION")}}),
                    ),
                    "statistics/read" => match serde_json::from_value(params["harness"].clone()) {
                        Ok(source) => tokio::task::spawn_blocking(move || statistics::read(source))
                            .await
                            .context("statistics worker stopped")
                            .and_then(|r| r),
                        Err(error) => Err(error.into()),
                    },
                    "statistics/limits" => {
                        let since = params["since"].as_i64().unwrap_or_default();
                        tokio::task::spawn_blocking(move || statistics::limit_history::read(since))
                            .await
                            .context("limit history worker stopped")
                            .and_then(|r| r)
                    }
                    _ if method.starts_with("project/") => {
                        self.projects.request(method, params).await
                    }
                    _ => match &self.host {
                        Host::Claude(host)
                            if method == "turn/steer" || method.starts_with("thread/queue/") =>
                        {
                            queue::request(host, method, params).await
                        }
                        Host::Claude(host) => {
                            claude::request(host, &self.cwd, method, params).await
                        }
                        Host::Antigravity(host) => {
                            antigravity::request(host, &self.cwd, method, params).await
                        }
                    },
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
                // A malformed decision must release the tool that was waiting.
                match &self.host {
                    Host::Claude(host) => {
                        if let Err(error) = host.resolve(&reply.id, reply.result).await {
                            let _ = host
                                .reject(&reply.id, format!("Invalid approval response: {error}"))
                                .await;
                        }
                    }
                    Host::Antigravity(host) => {
                        if host.resolve(&reply.id, reply.result).await.is_err() {
                            let _ = host.reject(&reply.id).await;
                        }
                    }
                }
                None
            }
            JSONRPCMessage::Error(reply) => {
                match &self.host {
                    Host::Claude(host) => {
                        let _ = host.reject(&reply.id, reply.error.message).await;
                    }
                    Host::Antigravity(host) => {
                        let _ = host.reject(&reply.id).await;
                    }
                }
                None
            }
            JSONRPCMessage::Notification(_) => None,
        }
    }
}

async fn serve(runtime: Arc<Runtime>, mut events: Events) -> Result<()> {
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
            Some(event) = events.next(&runtime) => Some(event?),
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
    let mut args = std::env::args().skip(1);
    let mode = args.next();
    let endpoint = args.next();
    #[cfg(unix)]
    match mode.as_deref() {
        Some("agent-hub") => return agent_tools::hub().await,
        Some("agent-mcp") => {
            return agent_tools::mcp(std::path::Path::new(
                &endpoint.context("missing agent socket")?,
            ))
            .await;
        }
        _ => {}
    }
    let server = endpoint
        .as_ref()
        .filter(|s| !s.is_empty())
        .map(|path| -> Result<_> {
            Ok(json!({"command": std::env::current_exe()?, "args": ["agent-mcp", path]}))
        })
        .transpose()?;
    let home = codex_utils_home_dir::find_codex_home()?;
    let azel_home = home.join("azel");
    let (host, events) = match mode.as_deref() {
        None | Some("claude") => {
            let (mut host, events) = ClaudeHost::new(&azel_home);
            if endpoint.is_some() {
                let config = server
                    .map(|spec| json!({"mcpServers": {"azel_agents": spec}}).to_string())
                    .unwrap_or_default();
                host = host.with_agent_tools(config);
            }
            (Host::Claude(host.clone()), Events::Claude { host, events })
        }
        Some("antigravity") => {
            let (host, events) = if let Some(mut spec) = server {
                spec["name"] = json!("azel_agents");
                spec["env"] = json!([]);
                AntigravityHost::with_agent_server(&azel_home, spec)
            } else {
                AntigravityHost::new(&azel_home)
            };
            (Host::Antigravity(host), Events::Antigravity(events))
        }
        Some(other) => bail!("unknown harness {other}; run with no argument or `antigravity`"),
    };
    let runtime = Arc::new(Runtime {
        host,
        agent_child: endpoint
            .as_deref()
            .and_then(|path| std::path::Path::new(path).file_name())
            .is_some_and(|role| role != "parent"),
        cwd: AbsolutePathBuf::current_dir()?,
        projects: Projects::new(home.as_path()),
    });
    let result = serve(runtime.clone(), events).await;
    runtime.host.shutdown().await;
    result
}
