//! Desktop queue and steering protocol. Both bridges use the same wire
//! format. The host decides whether a submission starts immediately and
//! whether steering can interrupt a reply in progress.

use crate::Host;
use anyhow::Context;
use anyhow::Result;
use anyhow::ensure;
use azel_antigravity_bridge::BridgeError as AntigravityError;
use azel_antigravity_bridge::QueueOutcome as AntigravityOutcome;
use azel_claude_bridge::BridgeError as ClaudeError;
use azel_claude_bridge::QueueOutcome as ClaudeOutcome;
use codex_app_server_protocol::ThreadQueueAddParams;
use codex_app_server_protocol::ThreadQueueAddResponse;
use codex_app_server_protocol::ThreadQueueDeleteParams;
use codex_app_server_protocol::ThreadQueueDeleteResponse;
use codex_app_server_protocol::ThreadQueueListParams;
use codex_app_server_protocol::ThreadQueueListResponse;
use codex_app_server_protocol::ThreadQueueStartParams;
use codex_app_server_protocol::ThreadQueueStartResponse;
use codex_app_server_protocol::ThreadQueueUpdateParams;
use codex_app_server_protocol::ThreadQueueUpdateResponse;
use codex_app_server_protocol::TurnSteerParams;
use codex_app_server_protocol::TurnSteerResponse;
use serde_json::Value;
use serde_json::json;
use uuid::Uuid;

pub(crate) async fn request(host: &Host, method: &str, params: Value) -> Result<Value> {
    match method {
        "turn/steer" => {
            let steer: TurnSteerParams = serde_json::from_value(params)?;
            ensure!(!steer.input.is_empty(), "turn input is empty");
            let client_id = steer
                .client_user_message_id
                .unwrap_or_else(|| Uuid::new_v4().to_string());
            let thread = session(host, &steer.thread_id)?;
            let turn_id = match host {
                Host::Claude(host) => host.steer(thread, steer.input, client_id).await?,
                Host::Antigravity(host) => host.steer(thread, steer.input, client_id)?,
            };
            Ok(serde_json::to_value(TurnSteerResponse { turn_id })?)
        }
        "thread/queue/list" => {
            let list: ThreadQueueListParams = serde_json::from_value(params)?;
            let thread = session(host, &list.thread_id)?;
            // An unopened session can be listed but never has a pending queue.
            let data = match host {
                Host::Claude(host) => match host.queue_list(thread) {
                    Err(ClaudeError::UnknownSession(_)) => Vec::new(),
                    result => result?,
                },
                Host::Antigravity(host) => match host.queue_list(thread) {
                    Err(AntigravityError::UnknownSession(_)) => Vec::new(),
                    result => result?,
                },
            };
            Ok(serde_json::to_value(ThreadQueueListResponse {
                data,
                next_cursor: None,
            })?)
        }
        "thread/queue/add" => {
            let add: ThreadQueueAddParams = serde_json::from_value(params)?;
            ensure!(!add.input.is_empty(), "queued input is empty");
            let thread = session(host, &add.thread_id)?;
            // When the session is idle, the bridge starts the turn instead of
            // creating a queued submission. The client accepts either reply.
            let queued_submission = match host {
                Host::Claude(host) => {
                    match host
                        .queue_add(thread, add.input, add.client_user_message_id)
                        .await?
                    {
                        ClaudeOutcome::Queued(submission) => submission,
                        ClaudeOutcome::Started(turn) => return Ok(json!({ "turn": turn })),
                    }
                }
                Host::Antigravity(host) => {
                    match host
                        .queue_add(thread, add.input, add.client_user_message_id)
                        .await?
                    {
                        AntigravityOutcome::Queued(submission) => submission,
                        AntigravityOutcome::Started(turn) => return Ok(json!({ "turn": turn })),
                    }
                }
            };
            Ok(serde_json::to_value(ThreadQueueAddResponse {
                queued_submission,
            })?)
        }
        "thread/queue/update" => {
            let update: ThreadQueueUpdateParams = serde_json::from_value(params)?;
            ensure!(!update.input.is_empty(), "queued input is empty");
            let thread = session(host, &update.thread_id)?;
            let id = &update.queued_submission_id;
            let queued_submission = match host {
                Host::Claude(host) => host.queue_update(thread, id, update.input)?,
                Host::Antigravity(host) => host.queue_update(thread, id, update.input)?,
            };
            Ok(serde_json::to_value(ThreadQueueUpdateResponse {
                queued_submission,
            })?)
        }
        "thread/queue/delete" => {
            let delete: ThreadQueueDeleteParams = serde_json::from_value(params)?;
            let thread = session(host, &delete.thread_id)?;
            let id = &delete.queued_submission_id;
            let deleted = match host {
                Host::Claude(host) => host.queue_delete(thread, id)?,
                Host::Antigravity(host) => host.queue_delete(thread, id)?,
            };
            Ok(serde_json::to_value(ThreadQueueDeleteResponse { deleted })?)
        }
        "thread/queue/start" => {
            let start: ThreadQueueStartParams = serde_json::from_value(params)?;
            let thread = session(host, &start.thread_id)?;
            if let Some(id) = start.queued_submission_id {
                // Both bridges start the oldest message. Move the chosen one first.
                let waiting = match host {
                    Host::Claude(host) => host.queue_list(thread)?,
                    Host::Antigravity(host) => host.queue_list(thread)?,
                }
                .iter()
                .any(|queued| queued.id == id);
                ensure!(waiting, "queued message {id} is no longer waiting");
                match host {
                    Host::Claude(host) => host.queue_reorder(thread, &[id])?,
                    Host::Antigravity(host) => host.queue_reorder(thread, &[id])?,
                }
            }
            let turn = match host {
                Host::Claude(host) => host.queue_start(thread).await?,
                Host::Antigravity(host) => host.queue_start(thread).await?,
            };
            Ok(serde_json::to_value(ThreadQueueStartResponse { turn })?)
        }
        _ => Err(super::UnknownMethod(method.to_string()).into()),
    }
}

/// Claude session IDs are UUIDs. Antigravity session IDs are opaque.
fn session<'a>(host: &Host, thread_id: &'a str) -> Result<&'a str> {
    if let Host::Claude(_) = host {
        Uuid::parse_str(thread_id).context("invalid Claude session ID")?;
    }
    Ok(thread_id)
}
