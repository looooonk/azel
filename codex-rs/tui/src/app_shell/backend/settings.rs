use super::app_shell_request_id;
use crate::app_server_session::AppServerSession;
use crate::app_theme::TuiAppTheme;
use crate::config_update::write_config_batch;
use codex_app_server_protocol::ClientRequest;
use codex_app_server_protocol::ConfigEdit;
use codex_app_server_protocol::ConfigValueWriteParams;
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
use codex_app_server_protocol::RequestId;
use codex_app_server_protocol::ThreadSettingsUpdateParams;
use codex_utils_absolute_path::AbsolutePathBuf;
use color_eyre::Result;
use std::future::Future;
use uuid::Uuid;

/// Persist settings and manage extensions, tools and config imports.
pub(in crate::app_shell) trait SettingsBackend {
    fn write_config(
        &mut self,
        edits: Vec<ConfigEdit>,
    ) -> impl Future<Output = Result<ConfigWriteResponse>> + Send;

    fn persist_settings_update_in_background(
        &self,
        edits: Vec<ConfigEdit>,
        thread_update: Option<ThreadSettingsUpdateParams>,
    ) -> impl Future<Output = Result<()>> + Send + 'static;

    /// Persists the terminal client's theme in its local user config.
    ///
    /// Implementations must not route this write through a connected remote
    /// app server because the theme belongs to the client rendering the TUI.
    fn persist_app_theme_in_background(
        &self,
        config_path: AbsolutePathBuf,
        app_theme: TuiAppTheme,
    ) -> impl Future<Output = Result<()>> + Send + 'static;

    fn mcp_server_status_list(
        &mut self,
        params: ListMcpServerStatusParams,
    ) -> impl Future<Output = Result<ListMcpServerStatusResponse>> + Send;

    fn mcp_server_oauth_login(
        &mut self,
        params: McpServerOauthLoginParams,
    ) -> impl Future<Output = Result<McpServerOauthLoginResponse>> + Send;

    fn mcp_server_refresh(
        &mut self,
    ) -> impl Future<Output = Result<McpServerRefreshResponse>> + Send;

    fn mcp_server_write_config(
        &mut self,
        server_name: String,
        value: serde_json::Value,
        merge_strategy: MergeStrategy,
    ) -> impl Future<Output = Result<ConfigWriteResponse>> + Send;

    fn plugin_list(
        &mut self,
        params: PluginListParams,
    ) -> impl Future<Output = Result<PluginListResponse>> + Send;

    fn plugin_install(
        &mut self,
        params: PluginInstallParams,
    ) -> impl Future<Output = Result<PluginInstallResponse>> + Send;

    fn plugin_uninstall(
        &mut self,
        params: PluginUninstallParams,
    ) -> impl Future<Output = Result<PluginUninstallResponse>> + Send;

    fn plugin_set_enabled(
        &mut self,
        plugin_id: String,
        enabled: bool,
    ) -> impl Future<Output = Result<ConfigWriteResponse>> + Send;

    fn external_agent_config_import_in_progress(&self) -> bool;

    fn external_agent_config_detect(
        &mut self,
        params: ExternalAgentConfigDetectParams,
    ) -> impl Future<Output = Result<ExternalAgentConfigDetectResponse>> + Send;

    fn external_agent_config_import(
        &mut self,
        migration_items: Vec<ExternalAgentConfigMigrationItem>,
    ) -> impl Future<Output = Result<()>> + Send;

    fn consume_external_agent_config_import_completion(&self) -> bool;
}

impl SettingsBackend for AppServerSession {
    async fn write_config(&mut self, edits: Vec<ConfigEdit>) -> Result<ConfigWriteResponse> {
        write_config_batch(AppServerSession::request_handle(self), edits).await
    }

    fn persist_settings_update_in_background(
        &self,
        edits: Vec<ConfigEdit>,
        thread_update: Option<ThreadSettingsUpdateParams>,
    ) -> impl Future<Output = Result<()>> + Send + 'static {
        let thread_update = thread_update
            .map(|params| AppServerSession::thread_settings_update_in_background(self, params));
        crate::app_shell::settings::persist_settings_update(
            AppServerSession::request_handle(self),
            edits,
            thread_update,
        )
    }

    // An `async fn` would capture `&self`, but callers must be able to spawn
    // this self-independent write as a `'static` background task.
    #[allow(clippy::manual_async_fn)]
    fn persist_app_theme_in_background(
        &self,
        config_path: AbsolutePathBuf,
        app_theme: TuiAppTheme,
    ) -> impl Future<Output = Result<()>> + Send + 'static {
        crate::app_shell::local_app_theme::persist(config_path, app_theme)
    }

    async fn mcp_server_status_list(
        &mut self,
        params: ListMcpServerStatusParams,
    ) -> Result<ListMcpServerStatusResponse> {
        AppServerSession::request_handle(self)
            .request_typed(ClientRequest::McpServerStatusList {
                request_id: app_shell_request_id("app-shell-mcp"),
                params,
            })
            .await
            .map_err(Into::into)
    }

    async fn mcp_server_oauth_login(
        &mut self,
        params: McpServerOauthLoginParams,
    ) -> Result<McpServerOauthLoginResponse> {
        AppServerSession::request_handle(self)
            .request_typed(ClientRequest::McpServerOauthLogin {
                request_id: app_shell_request_id("app-shell-mcp-login"),
                params,
            })
            .await
            .map_err(Into::into)
    }

    async fn mcp_server_refresh(&mut self) -> Result<McpServerRefreshResponse> {
        AppServerSession::request_handle(self)
            .request_typed(ClientRequest::McpServerRefresh {
                request_id: app_shell_request_id("app-shell-mcp-refresh"),
                params: None,
            })
            .await
            .map_err(Into::into)
    }

    async fn mcp_server_write_config(
        &mut self,
        server_name: String,
        value: serde_json::Value,
        merge_strategy: MergeStrategy,
    ) -> Result<ConfigWriteResponse> {
        AppServerSession::request_handle(self)
            .request_typed(ClientRequest::ConfigValueWrite {
                request_id: app_shell_request_id("app-shell-mcp-config"),
                params: ConfigValueWriteParams {
                    key_path: format!("mcp_servers.{}", serde_json::Value::String(server_name)),
                    value,
                    merge_strategy,
                    file_path: None,
                    expected_version: None,
                },
            })
            .await
            .map_err(Into::into)
    }

    async fn plugin_list(&mut self, params: PluginListParams) -> Result<PluginListResponse> {
        AppServerSession::request_handle(self)
            .request_typed(ClientRequest::PluginList {
                request_id: RequestId::String(format!("app-shell-plugin-{}", Uuid::new_v4())),
                params,
            })
            .await
            .map_err(Into::into)
    }

    async fn plugin_install(
        &mut self,
        params: PluginInstallParams,
    ) -> Result<PluginInstallResponse> {
        AppServerSession::request_handle(self)
            .request_typed(ClientRequest::PluginInstall {
                request_id: app_shell_request_id("app-shell-plugin-install"),
                params,
            })
            .await
            .map_err(Into::into)
    }

    async fn plugin_uninstall(
        &mut self,
        params: PluginUninstallParams,
    ) -> Result<PluginUninstallResponse> {
        AppServerSession::request_handle(self)
            .request_typed(ClientRequest::PluginUninstall {
                request_id: app_shell_request_id("app-shell-plugin-uninstall"),
                params,
            })
            .await
            .map_err(Into::into)
    }

    async fn plugin_set_enabled(
        &mut self,
        plugin_id: String,
        enabled: bool,
    ) -> Result<ConfigWriteResponse> {
        AppServerSession::request_handle(self)
            .request_typed(ClientRequest::ConfigValueWrite {
                request_id: app_shell_request_id("app-shell-plugin-enable"),
                params: ConfigValueWriteParams {
                    key_path: format!("plugins.{plugin_id}"),
                    value: serde_json::json!({ "enabled": enabled }),
                    merge_strategy: MergeStrategy::Upsert,
                    file_path: None,
                    expected_version: None,
                },
            })
            .await
            .map_err(Into::into)
    }

    fn external_agent_config_import_in_progress(&self) -> bool {
        AppServerSession::external_agent_config_import_in_progress(self)
    }

    async fn external_agent_config_detect(
        &mut self,
        params: ExternalAgentConfigDetectParams,
    ) -> Result<ExternalAgentConfigDetectResponse> {
        AppServerSession::external_agent_config_detect(self, params).await
    }

    async fn external_agent_config_import(
        &mut self,
        migration_items: Vec<ExternalAgentConfigMigrationItem>,
    ) -> Result<()> {
        AppServerSession::external_agent_config_import(self, migration_items).await
    }

    fn consume_external_agent_config_import_completion(&self) -> bool {
        AppServerSession::consume_external_agent_config_import_completion(self)
    }
}
