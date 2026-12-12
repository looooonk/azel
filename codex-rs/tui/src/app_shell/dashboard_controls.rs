//! Dashboard routing, the command palette, inventories, and rate limits.

use super::ShellState;
use super::backend::AppShellBackend;
use super::command_palette::CommandPaletteContext;
use super::command_palette::CommandPaletteEntry;
use super::command_palette::CommandPaletteState;
use super::command_palette::command_palette_entries;
use super::integrations::McpInventorySummary;
use super::integrations::PluginInventorySummary;
use super::navigation::DashboardRoute;
use super::workspace;
use azel_antigravity_bridge::ANTIGRAVITY_LIMIT_ID;
use azel_claude_bridge::CLAUDE_LIMIT_ID;
use azel_claude_bridge::is_claude_model_limit;
use codex_app_server_protocol::ListMcpServerStatusParams;
use codex_app_server_protocol::McpServerStatusDetail;
use codex_app_server_protocol::PluginListParams;
use codex_app_server_protocol::RateLimitSnapshot;

impl ShellState {
    pub(super) async fn refresh_workspace_status(
        &mut self,
        runner: &dyn crate::workspace_command::WorkspaceCommandExecutor,
    ) {
        let status = workspace::load_git_status(runner, std::path::Path::new(&self.cwd)).await;
        self.record_workspace_git_probe(status);
    }

    pub(super) async fn refresh_mcp_inventory<S>(&mut self, app_server: &mut S)
    where
        S: AppShellBackend,
    {
        let mut cursor = None;
        let mut response = codex_app_server_protocol::ListMcpServerStatusResponse {
            data: Vec::new(),
            next_cursor: None,
        };
        loop {
            match app_server
                .mcp_server_status_list(ListMcpServerStatusParams {
                    connector_id: None,
                    environment_id: None,
                    server_name: None,
                    cursor: cursor.clone(),
                    limit: Some(100),
                    detail: Some(McpServerStatusDetail::ToolsAndAuthOnly),
                    thread_id: Some(self.thread_id.to_string()),
                })
                .await
            {
                Ok(mut page) => {
                    cursor = page.next_cursor.take();
                    response.data.extend(page.data);
                    if cursor.is_none() {
                        self.mcp_inventory = McpInventorySummary::from_response(&response);
                        self.mcp_catalog = Some(response);
                        return;
                    }
                }
                Err(err) => {
                    self.mcp_inventory = McpInventorySummary::from_error(err.to_string());
                    self.mcp_catalog = None;
                    self.settings.set_error("failed to refresh mcp inventory");
                    return;
                }
            }
        }
    }

    pub(super) async fn refresh_plugin_inventory<S>(&mut self, app_server: &mut S)
    where
        S: AppShellBackend,
    {
        let cwd = match codex_utils_absolute_path::AbsolutePathBuf::try_from(
            std::path::PathBuf::from(&self.cwd),
        ) {
            Ok(cwd) => cwd,
            Err(err) => {
                self.plugin_inventory = PluginInventorySummary::from_error(err.to_string());
                self.plugin_catalog = None;
                self.settings.set_error("failed to refresh plugins");
                return;
            }
        };
        match app_server
            .plugin_list(PluginListParams {
                force_refetch: false,
                cwds: Some(vec![cwd]),
                marketplace_kinds: None,
            })
            .await
        {
            Ok(response) => {
                self.plugin_inventory = PluginInventorySummary::from_response(&response);
                self.plugin_catalog = Some(response);
            }
            Err(err) => {
                self.plugin_inventory = PluginInventorySummary::from_error(err.to_string());
                self.plugin_catalog = None;
                self.settings.set_error("failed to refresh plugins");
            }
        }
    }

    pub(super) fn apply_rate_limit_update(&mut self, snapshot: RateLimitSnapshot) {
        // The dashboard shows only the Claude subscription's overall limits,
        // not its limits on one model's usage.
        if snapshot
            .limit_id
            .as_deref()
            .is_some_and(is_claude_model_limit)
        {
            return;
        }
        self.request_rate_limits_refresh();
        let Some(limit_id) = snapshot.limit_id.as_deref() else {
            // Only Codex reports a limit without an ID, and its limits come
            // first. Another harness's limits must not absorb it.
            match self.rate_limits.first_mut().filter(|first| {
                !matches!(
                    first.limit_id.as_deref(),
                    Some(CLAUDE_LIMIT_ID | ANTIGRAVITY_LIMIT_ID)
                )
            }) {
                Some(first) => *first = merge_rate_limit_snapshot(first.clone(), snapshot),
                None => self.rate_limits.insert(0, snapshot),
            }
            return;
        };
        if let Some(existing) = self
            .rate_limits
            .iter_mut()
            .find(|existing| existing.limit_id.as_deref() == Some(limit_id))
        {
            *existing = merge_rate_limit_snapshot(existing.clone(), snapshot);
        } else {
            self.rate_limits.push(snapshot);
        }
    }

    pub(super) fn open_command_palette(&mut self) {
        self.close_agent_views();
        self.close_tool_output();
        self.close_diff_view();
        self.selector = None;
        self.command_palette = Some(CommandPaletteState::default());
        self.clear_transcript_selection();
        self.clear_text_selections();
    }

    pub(super) fn close_command_palette(&mut self) {
        self.command_palette = None;
    }

    pub(super) fn set_dashboard_route(&mut self, route: DashboardRoute) {
        if self.dashboard_route == route {
            return;
        }

        self.session_list.focused = false;
        self.settings.focused = false;
        self.agents_focused = false;
        self.projects.error = None;
        self.dashboard_route = route;
        self.dashboard_scroll.set(0);
    }

    pub(super) fn toggle_dashboard(&mut self) {
        self.dashboard_visible = !self.dashboard_visible;
        if !self.dashboard_visible {
            self.projects.error = None;
            self.cancel_dashboard_resize();
            self.session_list.focused = false;
            self.settings.focused = false;
            self.agents_focused = false;
        }
    }

    pub(super) fn command_palette_entries(&self) -> Vec<CommandPaletteEntry> {
        let mut entries = command_palette_entries(CommandPaletteContext {
            active_turn: self.active_turn_id.is_some(),
            can_copy_transcript: self.transcript_copy_text().is_some(),
            has_transcript: !self.transcript.is_empty(),
            harness_locked: self.harness_locked(),
        });
        if self.projects.library.is_some() {
            entries.push(CommandPaletteEntry {
                action: super::command_palette::CommandPaletteAction::ImportProjects,
                title: "Import existing projects",
                detail: "Preview the projects and chat assignments to copy into Azel",
                enabled: true,
            });
        }
        entries
    }

    pub(super) fn confirm_exit(&mut self) -> bool {
        if self.exit_confirmation_pending {
            return true;
        }

        self.exit_confirmation_pending = true;
        self.show_hint("press Esc or Ctrl+C again to exit");
        false
    }

    pub(super) fn resume_hint(&self) -> Option<String> {
        let id = self.thread_id.to_string();
        let target = self
            .thread_name
            .as_deref()
            .filter(|name| {
                self.bridged.is_none()
                    && !name.is_empty()
                    && !name.starts_with('-')
                    && !name.chars().any(char::is_control)
            })
            .unwrap_or(&id);
        shlex::try_join(["azel", "resume", target]).ok()
    }

    pub(super) fn dashboard_focused(&self) -> bool {
        self.dashboard_visible
            && (self.session_list.focused || self.settings.focused || self.agents_focused)
    }

    pub(super) fn status_spinner_active(&self) -> bool {
        self.animations
            && (self.has_pending_backend_actions()
                || self.active_turn_id.is_some()
                    && matches!(
                        self.status.as_str(),
                        "thinking" | "reasoning" | "retrying" | "waiting"
                    ))
    }
}

pub(super) fn merge_rate_limit_snapshot(
    mut base: RateLimitSnapshot,
    update: RateLimitSnapshot,
) -> RateLimitSnapshot {
    if update.limit_id.is_some() {
        base.limit_id = update.limit_id;
    }
    if update.limit_name.is_some() {
        base.limit_name = update.limit_name;
    }
    if update.primary.is_some() {
        base.primary = update.primary;
    }
    if update.secondary.is_some() {
        base.secondary = update.secondary;
    }
    if update.credits.is_some() {
        base.credits = update.credits;
    }
    if update.individual_limit.is_some() {
        base.individual_limit = update.individual_limit;
    }
    if update.plan_type.is_some() {
        base.plan_type = update.plan_type;
    }
    if update.rate_limit_reached_type.is_some() {
        base.rate_limit_reached_type = update.rate_limit_reached_type;
    }
    base
}
