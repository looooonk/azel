//! Thin desktop RPC bindings for the Claude bridge. The host owns each session.

use anyhow::Context;
use anyhow::Result;
use anyhow::ensure;
use azel_claude_bridge::BridgeError;
use azel_claude_bridge::ClaudeHost;
use azel_claude_bridge::ClaudeRateLimits;
use azel_claude_bridge::ClaudeThread;
use azel_claude_bridge::PermissionMode;
use azel_claude_bridge::ThreadSettings;
use azel_claude_bridge::ULTRACODE_EFFORT;
use azel_claude_bridge::Workspace;
use codex_app_server_protocol::ThreadListResponse;
use codex_app_server_protocol::TurnStartResponse;
use codex_app_server_protocol::UserInput;
use codex_utils_absolute_path::AbsolutePathBuf;
use serde::Deserialize;
use serde_json::Value;
use serde_json::json;
use std::cmp::Reverse;
use std::collections::HashMap;
use std::path::PathBuf;
use uuid::Uuid;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Choices {
    model: Option<String>,
    effort: Option<String>,
    permission_mode: Option<DesktopPermission>,
    fast_mode: Option<bool>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
enum DesktopPermission {
    Default,
    Plan,
    AcceptEdits,
    Auto,
    BypassPermissions,
}

impl Choices {
    fn settings(self) -> ThreadSettings {
        ThreadSettings {
            model: self.model,
            effort: self.effort,
            permission_mode: self.permission_mode.map(|mode| match mode {
                DesktopPermission::Default => PermissionMode::Default,
                DesktopPermission::Plan => PermissionMode::Plan,
                DesktopPermission::AcceptEdits => PermissionMode::AcceptEdits,
                DesktopPermission::Auto => PermissionMode::Auto,
                DesktopPermission::BypassPermissions => PermissionMode::BypassPermissions,
            }),
            fast_mode: self.fast_mode,
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Start {
    cwd: PathBuf,
    #[serde(default)]
    workspace_roots: Vec<PathBuf>,
    #[serde(flatten)]
    choices: Choices,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Turn {
    thread_id: Uuid,
    input: Vec<UserInput>,
    client_user_message_id: Option<String>,
    #[serde(flatten)]
    choices: Choices,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct List {
    cursor: Option<String>,
    limit: Option<usize>,
    archived: Option<bool>,
    search_term: Option<String>,
}

fn thread_result(host: &ClaudeHost, opened: ClaudeThread) -> Value {
    let mut thread = opened.thread;
    thread.turns = opened.turns;
    let settings = host.thread_settings(&thread.id).unwrap_or_default();
    let model = settings.model.as_ref().or(thread.model.as_ref());
    json!({"thread": thread, "model": model, "permissionMode": settings.permission_mode, "effort": settings.effort, "fastMode": settings.fast_mode})
}

fn picker_models(catalog: azel_claude_bridge::ClaudeCatalog) -> Vec<Value> {
    let ultracode = catalog.commands.iter().any(|command| {
        command.name == "effort"
            && command
                .argument_hint
                .as_deref()
                .is_some_and(|hint| hint.contains(ULTRACODE_EFFORT))
    });
    let mut models = Vec::new();
    for model in catalog.models {
        if model.value == "default" {
            continue;
        }
        let mut levels = model.supported_effort_levels;
        if ultracode
            && levels.iter().any(|level| level == "xhigh")
            && !levels.iter().any(|level| level == ULTRACODE_EFFORT)
        {
            levels.push(ULTRACODE_EFFORT.to_owned());
        }
        let preferred = model.display_name.eq_ignore_ascii_case("Opus 5.5");
        let initial = if preferred { "xhigh" } else { "high" };
        let effort = levels
            .iter()
            .find(|level| *level == initial)
            .or(levels.first());
        let efforts: Vec<_> = levels
            .iter()
            .map(|level| json!({"reasoningEffort": level, "description": level}))
            .collect();
        let tiers: Vec<_> = model
            .supports_fast_mode
            .then(|| json!({"id":"fast"}))
            .into_iter()
            .collect();
        models.push(json!({
            "id": model.value, "model": model.value, "displayName": model.display_name,
            "description": model.description, "isDefault": preferred, "serviceTiers": tiers,
            "supportedReasoningEfforts": efforts, "defaultReasoningEffort": effort
        }));
    }
    models
}

/// Shapes Claude's limits like Codex's `account/rateLimits/read` result: the
/// overall limits, and every snapshot by limit ID, each model's included.
fn rate_limits_result(limits: Option<ClaudeRateLimits>) -> Value {
    let Some(limits) = limits else {
        return json!({"rateLimits": null});
    };
    let by_id: HashMap<_, _> = limits
        .snapshots()
        .filter_map(|snapshot| Some((snapshot.limit_id.as_deref()?, snapshot)))
        .collect();
    json!({"rateLimits": &limits.overall, "rateLimitsByLimitId": by_id})
}

pub(crate) async fn request(
    host: &ClaudeHost,
    cwd: &AbsolutePathBuf,
    method: &str,
    params: Value,
) -> Result<Value> {
    match method {
        "account/rateLimits/read" => Ok(rate_limits_result(host.rate_limits_in(cwd).await)),
        "model/list" => {
            let catalog = host.model_catalog(cwd).await?;
            Ok(json!({"data": picker_models(catalog), "nextCursor": null}))
        }
        "thread/archive" | "thread/unarchive" => {
            let id = Uuid::parse_str(super::string(&params, "threadId")?)?;
            host.set_archived(&id.to_string(), method == "thread/archive")?;
            Ok(json!({}))
        }
        "thread/list" => {
            let list: List = serde_json::from_value(params)?;
            let limit = list.limit.unwrap_or(50).clamp(1, 200);
            let mut data = host
                .list_threads_complete(
                    list.archived.unwrap_or_default(),
                    list.search_term,
                    cwd.clone(),
                )
                .await?;
            // The host sorts by decreasing recency, then increasing ID. The cursor
            // remains meaningful when another window deletes or adds a session.
            if let Some(cursor) = list.cursor {
                let (time, id): (Option<i64>, String) =
                    serde_json::from_str(&cursor).context("invalid session cursor")?;
                data.retain(|row| (Reverse(row.recency_at), &row.id) > (Reverse(time), &id));
            }
            let next_cursor = if data.len() > limit {
                data.truncate(limit);
                data.last()
                    .map(|row| json!([row.recency_at, row.id]).to_string())
            } else {
                None
            };
            Ok(serde_json::to_value(ThreadListResponse {
                data,
                next_cursor,
                backwards_cursor: None,
                read_states: None,
            })?)
        }
        "thread/start" => {
            let start: Start = serde_json::from_value(params)?;
            let dir = AbsolutePathBuf::from_absolute_path_checked(start.cwd)?;
            ensure!(dir.is_dir(), "working directory does not exist");
            let roots = start
                .workspace_roots
                .into_iter()
                .map(AbsolutePathBuf::from_absolute_path_checked)
                .collect::<std::io::Result<Vec<_>>>()?;
            let workspace = Workspace::new(dir).with_additional_dirs(roots);
            let mut settings = start.choices.settings();
            settings
                .permission_mode
                .get_or_insert(PermissionMode::Default);
            let opened = host.start_thread(workspace, settings).await?;
            Ok(thread_result(host, opened))
        }
        "thread/read" | "thread/resume" => {
            let id = super::string(&params, "threadId")?;
            Uuid::parse_str(id).context("invalid Claude session ID")?;
            let opened = if method == "thread/resume" {
                let choices: Choices = serde_json::from_value(params.clone())?;
                let mut settings = choices.settings();
                let permission = settings
                    .permission_mode
                    .take()
                    .unwrap_or(PermissionMode::Default);
                let opened = host.resume_thread(id, settings, cwd.clone()).await?;
                if host
                    .thread_settings(id)
                    .and_then(|s| s.permission_mode)
                    .as_ref()
                    != Some(&permission)
                {
                    host.set_chat_permission(id, permission).await?;
                }
                opened
            } else {
                let mut opened = match host.read_thread(id, cwd.clone()).await {
                    Err(BridgeError::UnknownSession(_)) if params["parentThreadId"].is_string() => {
                        // Stored child identities are registered while reading the
                        // parent transcript. A fresh client may open a child first.
                        let parent = super::string(&params, "parentThreadId")?;
                        Uuid::parse_str(parent).context("invalid parent session ID")?;
                        host.read_thread(parent, cwd.clone()).await?;
                        host.read_thread(id, cwd.clone()).await?
                    }
                    result => result?,
                };
                if !params["includeTurns"].as_bool().unwrap_or_default() {
                    opened.turns.clear();
                }
                opened
            };
            Ok(thread_result(host, opened))
        }
        "turn/start" => {
            let turn: Turn = serde_json::from_value(params)?;
            ensure!(!turn.input.is_empty(), "turn input is empty");
            let client_id = turn
                .client_user_message_id
                .unwrap_or_else(|| Uuid::new_v4().to_string());
            let turn = host
                .start_turn(
                    &turn.thread_id.to_string(),
                    turn.input,
                    client_id,
                    turn.choices.settings(),
                )
                .await?;
            Ok(serde_json::to_value(TurnStartResponse { turn })?)
        }
        "thread/release" => {
            let id = super::string(&params, "threadId")?;
            Uuid::parse_str(id).context("invalid session ID")?;
            Ok(json!({"released": host.release_idle(id)}))
        }
        "turn/interrupt" => {
            host.interrupt_turn(
                super::string(&params, "threadId")?,
                super::string(&params, "turnId")?,
            )
            .await?;
            Ok(json!({}))
        }
        _ => Err(super::UnknownMethod(method.to_string()).into()),
    }
}

#[cfg(test)]
#[path = "claude_tests.rs"]
mod tests;
