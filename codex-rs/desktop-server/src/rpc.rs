//! Desktop JSON-RPC dispatch. Requests have exactly one reply. Responses
//! complete pending approvals and notifications are one-way.

use crate::Host;
use crate::Runtime;
use crate::antigravity;
use crate::claude;
use crate::queue;
use crate::statistics;
use anyhow::Context;
use anyhow::Result;
use codex_app_server_protocol::JSONRPCMessage;
use codex_app_server_protocol::ServerRequest;
use serde_json::Value;
use serde_json::json;
use std::fmt;

#[derive(Debug)]
pub(crate) struct UnknownMethod(pub(crate) String);

impl fmt::Display for UnknownMethod {
    fn fmt(&self, fmt: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(fmt, "unknown method {}", self.0)
    }
}

impl std::error::Error for UnknownMethod {}

fn rpc_error(error: anyhow::Error) -> Value {
    let code = if error.is::<UnknownMethod>() {
        -32601
    } else if error.is::<serde_json::Error>() {
        -32602
    } else {
        -32000
    };
    json!({"code": code, "message": format!("{error:#}")})
}

impl Runtime {
    // The standard approval card sometimes carries only a title or a path.
    // Include exact arguments only on a managed child's private connection.
    pub(crate) fn encode_request(&self, request: &ServerRequest) -> serde_json::Result<Value> {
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

    async fn request(&self, method: &str, params: Value) -> Result<Value> {
        match method {
            "initialize" => Ok(json!({
                "userAgent": "azel-desktop-server",
                "serverInfo": {
                    "name": "azel-desktop-server",
                    "version": env!("CARGO_PKG_VERSION"),
                },
            })),
            "statistics/read" => {
                let source = serde_json::from_value(params["harness"].clone())?;
                tokio::task::spawn_blocking(move || statistics::read(source))
                    .await
                    .context("statistics worker stopped")?
            }
            "statistics/limits" => {
                let since = params["since"].as_i64().unwrap_or_default();
                tokio::task::spawn_blocking(move || statistics::limit_history::read(since))
                    .await
                    .context("limit history worker stopped")?
            }
            _ if method.starts_with("project/") => self.projects.request(method, params).await,
            _ if method == "turn/steer" || method.starts_with("thread/queue/") => {
                queue::request(&self.host, method, params).await
            }
            _ => match &self.host {
                Host::Claude(host) => claude::request(host, &self.cwd, method, params).await,
                Host::Antigravity(host) => {
                    antigravity::request(host, &self.cwd, method, params).await
                }
            },
        }
    }

    pub(crate) async fn handle(&self, message: JSONRPCMessage) -> Option<Value> {
        match message {
            JSONRPCMessage::Request(req) => {
                let params = req.params.unwrap_or_else(|| json!({}));
                Some(match self.request(&req.method, params).await {
                    Ok(result) => json!({"id": req.id, "result": result}),
                    Err(error) => json!({"id": req.id, "error": rpc_error(error)}),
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
