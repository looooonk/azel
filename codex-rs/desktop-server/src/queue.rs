//! Messages a desktop client sends into a running Claude Code turn or queues
//! behind it. The bridge owns the queue and sends each message when the turn
//! before it ends.

use anyhow::Context;
use anyhow::Result;
use anyhow::ensure;
use azel_claude_bridge::BridgeError;
use azel_claude_bridge::ClaudeHost;
use azel_claude_bridge::QueueOutcome;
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

pub(crate) async fn request(host: &ClaudeHost, method: &str, params: Value) -> Result<Value> {
    match method {
        "turn/steer" => {
            let steer: TurnSteerParams = serde_json::from_value(params)?;
            ensure!(!steer.input.is_empty(), "turn input is empty");
            let client_id = steer
                .client_user_message_id
                .unwrap_or_else(|| Uuid::new_v4().to_string());
            let turn_id = host
                .steer(session(&steer.thread_id)?, steer.input, client_id)
                .await?;
            Ok(serde_json::to_value(TurnSteerResponse { turn_id })?)
        }
        "thread/queue/list" => {
            let list: ThreadQueueListParams = serde_json::from_value(params)?;
            let data = match host.queue_list(session(&list.thread_id)?) {
                // Only an open session can hold queued messages.
                Err(BridgeError::UnknownSession(_)) => Vec::new(),
                result => result?,
            };
            Ok(serde_json::to_value(ThreadQueueListResponse {
                data,
                next_cursor: None,
            })?)
        }
        "thread/queue/add" => {
            let add: ThreadQueueAddParams = serde_json::from_value(params)?;
            ensure!(!add.input.is_empty(), "queued input is empty");
            let outcome = host
                .queue_add(
                    session(&add.thread_id)?,
                    add.input,
                    add.client_user_message_id,
                )
                .await?;
            Ok(match outcome {
                QueueOutcome::Queued(queued_submission) => {
                    serde_json::to_value(ThreadQueueAddResponse { queued_submission })?
                }
                // Nothing was running, so the message started a turn at once.
                QueueOutcome::Started(turn) => json!({ "turn": turn }),
            })
        }
        "thread/queue/update" => {
            let update: ThreadQueueUpdateParams = serde_json::from_value(params)?;
            ensure!(!update.input.is_empty(), "queued input is empty");
            let queued_submission = host.queue_update(
                session(&update.thread_id)?,
                &update.queued_submission_id,
                update.input,
            )?;
            Ok(serde_json::to_value(ThreadQueueUpdateResponse {
                queued_submission,
            })?)
        }
        "thread/queue/delete" => {
            let delete: ThreadQueueDeleteParams = serde_json::from_value(params)?;
            let deleted =
                host.queue_delete(session(&delete.thread_id)?, &delete.queued_submission_id)?;
            Ok(serde_json::to_value(ThreadQueueDeleteResponse { deleted })?)
        }
        "thread/queue/start" => {
            let start: ThreadQueueStartParams = serde_json::from_value(params)?;
            let thread = session(&start.thread_id)?;
            if let Some(id) = start.queued_submission_id {
                // The bridge starts the oldest message, so move the chosen one first.
                ensure!(
                    host.queue_list(thread)?
                        .iter()
                        .any(|queued| queued.id == id),
                    "queued message {id} is no longer waiting"
                );
                host.queue_reorder(thread, &[id])?;
            }
            let turn = host.queue_start(thread).await?;
            Ok(serde_json::to_value(ThreadQueueStartResponse { turn })?)
        }
        _ => Err(super::UnknownMethod(method.to_string()).into()),
    }
}

fn session(thread_id: &str) -> Result<&str> {
    Uuid::parse_str(thread_id).context("invalid Claude session ID")?;
    Ok(thread_id)
}
