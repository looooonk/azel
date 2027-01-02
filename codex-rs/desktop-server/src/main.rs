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
mod params;
mod projects;
mod queue;
mod rpc;
mod statistics;
mod transport;

use anyhow::Context;
use anyhow::Result;
use anyhow::bail;
use azel_antigravity_bridge::AntigravityHost;
use azel_claude_bridge::ClaudeHost;
use codex_utils_absolute_path::AbsolutePathBuf;
use projects::Projects;
use serde_json::json;
use std::sync::Arc;
use transport::Events;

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

struct Runtime {
    host: Host,
    agent_child: bool,
    cwd: AbsolutePathBuf,
    projects: Projects,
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
    let result = transport::serve(runtime.clone(), events).await;
    runtime.host.shutdown().await;
    result
}
