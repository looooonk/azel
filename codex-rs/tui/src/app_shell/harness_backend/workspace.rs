//! Workspace requests that Claude Code sessions answer themselves: models,
//! archive, rename, plan mode, background tasks, MCP servers, and plugins.

use super::super::workspace_requests::WorkspaceRequest;
use super::super::workspace_requests::WorkspaceResponse;
use super::ClaudeSide;
use crate::harness::claude_model_presets;
use codex_protocol::ThreadId;
use color_eyre::Result;
use color_eyre::eyre::eyre;

/// Whether a workspace request goes to Claude Code instead of Codex.
pub(super) fn routes_to_claude(request: &WorkspaceRequest, claude_thread: bool) -> bool {
    match request {
        WorkspaceRequest::Account {
            command: super::super::workspace_requests::AccountCommand::Refresh,
            provider,
        } => provider == azel_claude_bridge::CLAUDE_PROVIDER_ID,
        WorkspaceRequest::ClaudeMcp | WorkspaceRequest::ClaudePlugins => true,
        WorkspaceRequest::Archive
        | WorkspaceRequest::Rename(_)
        | WorkspaceRequest::Plan(_)
        | WorkspaceRequest::Background
        | WorkspaceRequest::Clean => claude_thread,
        _ => false,
    }
}

pub(super) fn unsupported<T>(what: &str) -> Result<T> {
    Err(eyre!("{what} is not available in Claude Code sessions"))
}

pub(super) async fn claude_request(
    claude: ClaudeSide,
    thread_id: ThreadId,
    request: WorkspaceRequest,
) -> Result<WorkspaceResponse> {
    let id = thread_id.to_string();
    match request {
        WorkspaceRequest::Account { .. } => {
            let catalog = claude.host.warm_up(&claude.fallback_cwd()).await;
            Ok(WorkspaceResponse::AccountChanged {
                models: catalog
                    .map(|catalog| claude_model_presets(&catalog))
                    .map_err(|error| error.to_string()),
            })
        }
        WorkspaceRequest::Archive => {
            claude.host.set_archived(&id, /*archived*/ true)?;
            Ok(WorkspaceResponse::Archived)
        }
        WorkspaceRequest::Rename(name) => {
            claude.host.rename(&id, name).await?;
            Ok(WorkspaceResponse::Notice("Session renamed".to_string()))
        }
        WorkspaceRequest::Plan(mode) => {
            let plan = mode.mode == codex_protocol::config_types::ModeKind::Plan;
            let permission = if plan {
                azel_claude_bridge::PermissionMode::Plan
            } else {
                azel_claude_bridge::PermissionMode::Default
            };
            claude
                .host
                .update_settings(
                    &id,
                    azel_claude_bridge::ThreadSettings {
                        permission_mode: Some(permission),
                        ..Default::default()
                    },
                )
                .await?;
            Ok(WorkspaceResponse::Mode(mode))
        }
        WorkspaceRequest::ClaudeMcp => {
            let status = claude
                .host
                .control(&id, azel_claude_bridge::ClaudeRequest::McpStatus {})
                .await?;
            Ok(WorkspaceResponse::Report(
                "Claude Code MCP servers",
                describe_mcp(&status),
            ))
        }
        WorkspaceRequest::ClaudePlugins => {
            let settings = claude
                .host
                .control(&id, azel_claude_bridge::ClaudeRequest::GetSettings {})
                .await?;
            Ok(WorkspaceResponse::Report(
                "Claude Code plugins",
                describe_plugins(&settings),
            ))
        }
        WorkspaceRequest::Background => Ok(WorkspaceResponse::Report(
            "Background tasks",
            describe_tasks(&claude.host.background_tasks(&id)),
        )),
        WorkspaceRequest::Clean => {
            let stopped = claude.host.stop_background_tasks(&id).await?;
            Ok(WorkspaceResponse::Notice(match stopped {
                0 => "No background tasks are running.".to_string(),
                1 => "Stopped 1 background task.".to_string(),
                count => format!("Stopped {count} background tasks."),
            }))
        }
        _ => unsupported("This action"),
    }
}

/// The `/ps` report for a Claude Code session's background tasks.
fn describe_tasks(tasks: &[azel_claude_bridge::BackgroundTask]) -> String {
    use azel_claude_bridge::TaskKind;
    use azel_claude_bridge::TaskStatus;
    if tasks.is_empty() {
        return "No background tasks.".to_string();
    }
    let now = chrono::Utc::now().timestamp_millis();
    tasks
        .iter()
        .map(|task| {
            let status = match task.status {
                TaskStatus::Running => "● running",
                TaskStatus::Completed => "✓ done",
                TaskStatus::Failed => "✗ failed",
                TaskStatus::Stopped => "■ stopped",
            };
            let kind = match task.kind {
                TaskKind::Shell => "shell",
                TaskKind::Monitor => "monitor",
                TaskKind::Agent => "agent",
                TaskKind::Other => "task",
            };
            let elapsed = task.ended_at_ms.unwrap_or(now) - task.started_at_ms;
            let seconds = elapsed.max(0) / 1000;
            let elapsed = if seconds >= 60 {
                format!("{}m{:02}s", seconds / 60, seconds % 60)
            } else {
                format!("{seconds}s")
            };
            format!("{status:<10} {kind:<8} {elapsed:>7}  {}", task.description)
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// The `/mcp` report for a Claude Code session, from its `mcp_status` reply.
fn describe_mcp(status: &serde_json::Value) -> String {
    let servers = status
        .get("mcpServers")
        .and_then(serde_json::Value::as_array)
        .cloned()
        .unwrap_or_default();
    if servers.is_empty() {
        return "No MCP servers are configured for Claude Code.".to_string();
    }
    servers
        .iter()
        .map(|server| {
            let field = |key: &str| {
                server
                    .get(key)
                    .and_then(serde_json::Value::as_str)
                    .unwrap_or_default()
            };
            let mark = match field("status") {
                "connected" => "● connected",
                "pending" => "◌ starting",
                "needs-auth" => "◆ needs sign-in",
                "disabled" => "○ disabled",
                "failed" => "✗ failed",
                other => other,
            };
            let tools = server
                .get("tools")
                .and_then(serde_json::Value::as_array)
                .map(|tools| format!(" · {} tools", tools.len()))
                .unwrap_or_default();
            format!(
                "{mark:<16} {}  {} · {}{tools}",
                field("name"),
                field("transport"),
                field("scope")
            )
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// The `/plugins` report for a Claude Code session, from its settings.
fn describe_plugins(settings: &serde_json::Value) -> String {
    let plugins = settings
        .get("effective")
        .and_then(|effective| effective.get("enabledPlugins"))
        .and_then(serde_json::Value::as_object);
    let mut lines: Vec<String> = plugins
        .into_iter()
        .flatten()
        .map(|(name, enabled)| {
            let mark = if enabled.as_bool() == Some(false) {
                "○ off"
            } else {
                "● on "
            };
            format!("{mark}  {name}")
        })
        .collect();
    if lines.is_empty() {
        return "No Claude Code plugins are enabled. Install them with `claude plugin install`."
            .to_string();
    }
    lines.sort();
    lines.join("\n")
}
