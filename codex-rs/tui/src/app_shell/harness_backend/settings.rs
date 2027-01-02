use super::HarnessBackend;
use crate::app_shell::backend::SettingsBackend;
use crate::app_theme::TuiAppTheme;
use crate::harness::Harness;
use codex_app_server_protocol::ConfigEdit;
use codex_app_server_protocol::ConfigWriteResponse;
use codex_app_server_protocol::ExternalAgentConfigDetectParams;
use codex_app_server_protocol::ExternalAgentConfigDetectResponse;
use codex_app_server_protocol::ExternalAgentConfigMigrationItem;
use codex_app_server_protocol::ListMcpServerStatusParams;
use codex_app_server_protocol::ListMcpServerStatusResponse;
use codex_app_server_protocol::McpServerOauthLoginParams;
use codex_app_server_protocol::McpServerOauthLoginResponse;
use codex_app_server_protocol::McpServerRefreshResponse;
use codex_app_server_protocol::MergeStrategy;
use codex_app_server_protocol::PluginInstallParams;
use codex_app_server_protocol::PluginInstallResponse;
use codex_app_server_protocol::PluginListParams;
use codex_app_server_protocol::PluginListResponse;
use codex_app_server_protocol::PluginUninstallParams;
use codex_app_server_protocol::PluginUninstallResponse;
use codex_app_server_protocol::ThreadSettingsUpdateParams;
use codex_utils_absolute_path::AbsolutePathBuf;
use color_eyre::Result;
use futures::future::BoxFuture;
use std::future::Future;

impl SettingsBackend for HarnessBackend {
    async fn write_config(&mut self, edits: Vec<ConfigEdit>) -> Result<ConfigWriteResponse> {
        SettingsBackend::write_config(&mut self.codex, edits).await
    }

    fn persist_settings_update_in_background(
        &self,
        edits: Vec<ConfigEdit>,
        thread_update: Option<ThreadSettingsUpdateParams>,
    ) -> impl Future<Output = Result<()>> + Send + 'static {
        // Bridged harness choices are kept by Azel, never written to Codex's config.
        let harness = thread_update.as_ref().map_or(Harness::Codex, |update| {
            self.owners().of_id(&update.thread_id)
        });
        let saved: BoxFuture<'static, Result<()>> = match (harness, thread_update) {
            (Harness::ClaudeCode, Some(update)) => Box::pin(self.claude.update_settings(update)),
            (Harness::Antigravity, Some(update)) => {
                Box::pin(self.antigravity.update_settings(update))
            }
            (Harness::Codex, thread_update) | (_, thread_update @ None) => {
                Box::pin(SettingsBackend::persist_settings_update_in_background(
                    &self.codex,
                    edits,
                    thread_update,
                ))
            }
        };
        saved
    }

    fn persist_app_theme_in_background(
        &self,
        config_path: AbsolutePathBuf,
        app_theme: TuiAppTheme,
    ) -> impl Future<Output = Result<()>> + Send + 'static {
        SettingsBackend::persist_app_theme_in_background(&self.codex, config_path, app_theme)
    }

    async fn mcp_server_status_list(
        &mut self,
        params: ListMcpServerStatusParams,
    ) -> Result<ListMcpServerStatusResponse> {
        SettingsBackend::mcp_server_status_list(&mut self.codex, params).await
    }

    async fn mcp_server_oauth_login(
        &mut self,
        params: McpServerOauthLoginParams,
    ) -> Result<McpServerOauthLoginResponse> {
        SettingsBackend::mcp_server_oauth_login(&mut self.codex, params).await
    }

    async fn mcp_server_refresh(&mut self) -> Result<McpServerRefreshResponse> {
        SettingsBackend::mcp_server_refresh(&mut self.codex).await
    }

    async fn mcp_server_write_config(
        &mut self,
        server_name: String,
        value: serde_json::Value,
        merge_strategy: MergeStrategy,
    ) -> Result<ConfigWriteResponse> {
        SettingsBackend::mcp_server_write_config(
            &mut self.codex,
            server_name,
            value,
            merge_strategy,
        )
        .await
    }

    async fn plugin_list(&mut self, params: PluginListParams) -> Result<PluginListResponse> {
        SettingsBackend::plugin_list(&mut self.codex, params).await
    }

    async fn plugin_install(
        &mut self,
        params: PluginInstallParams,
    ) -> Result<PluginInstallResponse> {
        SettingsBackend::plugin_install(&mut self.codex, params).await
    }

    async fn plugin_uninstall(
        &mut self,
        params: PluginUninstallParams,
    ) -> Result<PluginUninstallResponse> {
        SettingsBackend::plugin_uninstall(&mut self.codex, params).await
    }

    async fn plugin_set_enabled(
        &mut self,
        plugin_id: String,
        enabled: bool,
    ) -> Result<ConfigWriteResponse> {
        SettingsBackend::plugin_set_enabled(&mut self.codex, plugin_id, enabled).await
    }

    fn external_agent_config_import_in_progress(&self) -> bool {
        SettingsBackend::external_agent_config_import_in_progress(&self.codex)
    }

    async fn external_agent_config_detect(
        &mut self,
        params: ExternalAgentConfigDetectParams,
    ) -> Result<ExternalAgentConfigDetectResponse> {
        SettingsBackend::external_agent_config_detect(&mut self.codex, params).await
    }

    async fn external_agent_config_import(
        &mut self,
        migration_items: Vec<ExternalAgentConfigMigrationItem>,
    ) -> Result<()> {
        SettingsBackend::external_agent_config_import(&mut self.codex, migration_items).await
    }

    fn consume_external_agent_config_import_completion(&self) -> bool {
        SettingsBackend::consume_external_agent_config_import_completion(&self.codex)
    }
}
