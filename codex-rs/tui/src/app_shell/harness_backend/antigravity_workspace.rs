//! Workspace requests that Antigravity conversations answer themselves:
//! models, archive, rename, and plan mode.

use super::super::workspace_requests::AccountCommand;
use super::super::workspace_requests::WorkspaceRequest;
use super::super::workspace_requests::WorkspaceResponse;
use super::AntigravitySide;
use crate::harness::antigravity_model_presets;
use azel_antigravity_bridge::ANTIGRAVITY_PROVIDER_ID;
use azel_antigravity_bridge::AntigravitySettings;
use codex_protocol::ThreadId;
use color_eyre::Result;
use color_eyre::eyre::eyre;

/// Whether a workspace request goes to Antigravity instead of Codex.
pub(super) fn routes_to_antigravity(request: &WorkspaceRequest, antigravity_thread: bool) -> bool {
    match request {
        WorkspaceRequest::Account {
            command: AccountCommand::Refresh,
            provider,
        } => provider == ANTIGRAVITY_PROVIDER_ID,
        WorkspaceRequest::Archive
        | WorkspaceRequest::Rename(_)
        | WorkspaceRequest::Plan(_)
        | WorkspaceRequest::Background
        | WorkspaceRequest::Clean
        | WorkspaceRequest::ClaudeMcp
        | WorkspaceRequest::ClaudePlugins => antigravity_thread,
        _ => false,
    }
}

pub(super) async fn antigravity_request(
    side: AntigravitySide,
    thread_id: ThreadId,
    request: WorkspaceRequest,
) -> Result<WorkspaceResponse> {
    let id = thread_id.to_string();
    match request {
        WorkspaceRequest::Account { .. } => {
            // A conversation that just started already reported the catalog.
            let catalog = match side.host.cached_catalog() {
                Some(catalog) => Ok(catalog),
                None => side.host.warm_up(&side.fallback_cwd()).await,
            };
            Ok(WorkspaceResponse::AccountChanged {
                models: catalog
                    .map(|catalog| antigravity_model_presets(&catalog))
                    .map_err(|error| error.to_string()),
            })
        }
        WorkspaceRequest::Archive => {
            side.host.set_archived(&id, /*archived*/ true)?;
            Ok(WorkspaceResponse::Archived)
        }
        WorkspaceRequest::Plan(mode) => {
            let plan = mode.mode == codex_protocol::config_types::ModeKind::Plan;
            let settings = AntigravitySettings {
                mode: Some(if plan { "plan" } else { "default" }.to_string()),
                ..AntigravitySettings::default()
            };
            side.host.update_settings(&id, settings).await?;
            Ok(WorkspaceResponse::Mode(mode))
        }
        WorkspaceRequest::Rename(_) => Err(eyre!(
            "Antigravity names its conversations itself; Azel cannot rename them"
        )),
        WorkspaceRequest::ClaudeMcp | WorkspaceRequest::ClaudePlugins => Err(eyre!(
            "Antigravity manages its own MCP servers and extensions; change them in agy"
        )),
        WorkspaceRequest::Background | WorkspaceRequest::Clean => Ok(WorkspaceResponse::Notice(
            "Antigravity reports no background tasks to Azel.".to_string(),
        )),
        _ => Err(eyre!(
            "This action is not available in Antigravity sessions"
        )),
    }
}
