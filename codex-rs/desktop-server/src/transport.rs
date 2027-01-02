//! Multiplex the client's input, completed requests, and harness events.
//! Only this loop writes stdout, so a notification can never split a reply.
//! Closing stdin stops new work but lets in-flight requests finish.

use crate::Runtime;
use anyhow::Result;
use azel_claude_bridge::ClaudeHost;
use codex_app_server_protocol::ServerNotification;
use serde_json::Value;
use serde_json::json;
use std::sync::Arc;
use tokio::io::AsyncBufReadExt;
use tokio::io::AsyncWriteExt;
use tokio::io::BufReader;
use tokio::sync::mpsc;
use tokio::task::JoinSet;

/// What the harness reports, before it is sent to the client.
pub(crate) enum Events {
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

pub(crate) async fn serve(runtime: Arc<Runtime>, mut events: Events) -> Result<()> {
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
