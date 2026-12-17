//! Desktop RPC bindings for Antigravity, served when the desktop server runs
//! as `azel-desktop-server antigravity`. The bridge owns each conversation
//! and the `agy acp` processes; this module only shapes requests and replies
//! like the Claude Code bindings, so the desktop client treats both alike.

use crate::limits::rate_limits_result;
use crate::paging::List;
use crate::paging::page;
use anyhow::Result;
use anyhow::bail;
use anyhow::ensure;
use azel_antigravity_bridge::AntigravityCatalog;
use azel_antigravity_bridge::AntigravityHost;
use azel_antigravity_bridge::AntigravitySettings;
use azel_antigravity_bridge::AntigravityThread;
use azel_antigravity_bridge::ListFilter;
use codex_app_server_protocol::TurnStartResponse;
use codex_app_server_protocol::UserInput;
use codex_utils_absolute_path::AbsolutePathBuf;
use serde::Deserialize;
use serde_json::Value;
use serde_json::json;
use std::path::PathBuf;
use uuid::Uuid;

mod queue;

/// The model, thinking level, and permission mode a client picked, by the
/// names the Claude Code bindings use. Fields Antigravity lacks, such as
/// fast mode, are ignored.
#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase")]
struct Choices {
    model: Option<String>,
    effort: Option<String>,
    permission_mode: Option<String>,
}

impl Choices {
    fn settings(self) -> Result<AntigravitySettings> {
        let mode = match self.permission_mode.as_deref() {
            None => None,
            Some(mode) => Some(antigravity_mode(mode)?.to_string()),
        };
        Ok(AntigravitySettings {
            model: self.model.filter(|model| !model.is_empty()),
            thought_level: self.effort.filter(|effort| !effort.is_empty()),
            mode,
        })
    }
}

/// The bridge setting for a desktop permission mode.
fn antigravity_mode(desktop: &str) -> Result<&'static str> {
    Ok(match desktop {
        "default" => "default",
        "plan" => "plan",
        "acceptEdits" => "accept-edits",
        "auto" => "auto",
        "bypassPermissions" => AntigravitySettings::FULL_ACCESS,
        other => bail!("Antigravity has no {other} permission mode"),
    })
}

/// The desktop name for an Antigravity mode, when the client knows it.
fn desktop_mode(antigravity: &str) -> Option<&'static str> {
    match antigravity {
        "default" => Some("default"),
        "plan" => Some("plan"),
        "accept-edits" => Some("acceptEdits"),
        "auto" => Some("auto"),
        AntigravitySettings::FULL_ACCESS => Some("bypassPermissions"),
        _ => None,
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
    thread_id: String,
    input: Vec<UserInput>,
    client_user_message_id: Option<String>,
    #[serde(flatten)]
    choices: Choices,
}

/// A conversation with the settings Antigravity accepted for it.
fn thread_result(host: &AntigravityHost, opened: AntigravityThread) -> Value {
    let mut thread = opened.thread;
    thread.turns = opened.turns;
    let settings = host.thread_settings(&thread.id).unwrap_or_default();
    json!({
        "thread": thread,
        "model": settings.model,
        "effort": settings.thought_level,
        "permissionMode": settings.mode.as_deref().and_then(desktop_mode),
    })
}

/// The models Antigravity offers, shaped like Codex's `model/list` entries,
/// with Antigravity's thinking levels as the reasoning efforts.
fn picker_models(catalog: &AntigravityCatalog) -> Vec<Value> {
    catalog
        .models
        .iter()
        .map(|model| {
            let efforts: Vec<Value> = model
                .levels
                .iter()
                .map(|level| json!({"reasoningEffort": level.id, "description": level.name}))
                .collect();
            let default_effort = catalog
                .default_level
                .as_ref()
                .filter(|level| model.levels.iter().any(|choice| choice.id == **level))
                .or_else(|| model.levels.first().map(|level| &level.id));
            json!({
                "id": model.id, "model": model.id, "displayName": model.name,
                "description": model.description.clone().unwrap_or_default(),
                "isDefault": catalog.default_model.as_deref() == Some(model.id.as_str()),
                "serviceTiers": [], "supportedReasoningEfforts": efforts,
                "defaultReasoningEffort": default_effort,
            })
        })
        .collect()
}

pub(crate) async fn request(
    host: &AntigravityHost,
    cwd: &AbsolutePathBuf,
    method: &str,
    params: Value,
) -> Result<Value> {
    match method {
        "account/rateLimits/read" => Ok(rate_limits_result(host.rate_limits().iter())),
        "model/list" => {
            let catalog = match host.cached_catalog() {
                Some(catalog) => catalog,
                None => host.warm_up(cwd).await?,
            };
            Ok(json!({"data": picker_models(&catalog), "nextCursor": null}))
        }
        "thread/archive" | "thread/unarchive" => {
            let id = session(&params)?;
            host.set_archived(id, method == "thread/archive")?;
            Ok(json!({}))
        }
        "thread/list" => {
            let list: List = serde_json::from_value(params)?;
            let filter = ListFilter {
                cwd: None,
                archived: list.archived.unwrap_or_default(),
                search: list.search_term.clone(),
            };
            let data = host.list_threads(&filter, cwd).await?;
            Ok(serde_json::to_value(page(data, &list)?)?)
        }
        "thread/start" => {
            let start: Start = serde_json::from_value(params)?;
            let dir = AbsolutePathBuf::from_absolute_path_checked(start.cwd)?;
            ensure!(dir.is_dir(), "working directory does not exist");
            for root in &start.workspace_roots {
                ensure!(root.is_absolute(), "workspace roots must be absolute paths");
            }
            let roots = start
                .workspace_roots
                .into_iter()
                .filter(|root| root.as_path() != dir.as_path())
                .collect();
            let opened = host
                .start_thread(dir, roots, start.choices.settings()?)
                .await?;
            Ok(thread_result(host, opened))
        }
        "thread/fork" => {
            let id = session(&params)?;
            let turn = super::string(&params, "lastTurnId")?;
            let opened = host.fork_thread_through(id, turn, cwd.clone()).await?;
            Ok(thread_result(host, opened))
        }
        "thread/read" => {
            let id = session(&params)?;
            let mut opened = host.read_thread(id, cwd.clone()).await?;
            if !params["includeTurns"].as_bool().unwrap_or_default() {
                opened.turns.clear();
            }
            Ok(thread_result(host, opened))
        }
        "thread/resume" => {
            let id = session(&params)?.to_string();
            let wanted = Choices::deserialize(&params)?.settings()?;
            let opened = host.resume_thread(&id, cwd.clone()).await?;
            if wanted != AntigravitySettings::default() {
                host.update_settings(&id, wanted).await?;
            }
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
                    &turn.thread_id,
                    turn.input,
                    client_id,
                    turn.choices.settings()?,
                )
                .await?;
            Ok(serde_json::to_value(TurnStartResponse { turn })?)
        }
        "thread/release" => Ok(json!({"released": host.release(session(&params)?).await})),
        "turn/interrupt" => {
            host.interrupt(session(&params)?).await?;
            Ok(json!({}))
        }
        _ if method == "turn/steer" || method.starts_with("thread/queue/") => {
            queue::request(host, method, params).await
        }
        _ => Err(super::UnknownMethod(method.to_string()).into()),
    }
}

/// The conversation a request names.
fn session(params: &Value) -> Result<&str> {
    let id = super::string(params, "threadId")?;
    ensure!(!id.trim().is_empty(), "expected an Antigravity session ID");
    Ok(id)
}

#[cfg(test)]
#[path = "antigravity_tests.rs"]
mod tests;
