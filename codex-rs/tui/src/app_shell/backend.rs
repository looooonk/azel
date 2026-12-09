use super::account_limits::AccountLimitsRefresh;
use super::account_limits::HARNESS_ANSWER_BUDGET;
use super::queued_messages::QueueRpc;
use super::queued_messages::QueueRpcResponse;
use crate::app_server_session::AgentHistoryTask;
use crate::app_server_session::AppServerStartedThread;
use crate::app_server_session::ForkGoalContinuation;
use crate::app_server_session::TurnPermissionsOverride;
use crate::app_theme::TuiAppTheme;
use crate::legacy_core::config::Config;
use codex_app_server_client::AppServerEvent;
use codex_app_server_client::TypedRequestError;
use codex_app_server_protocol::ConfigEdit;
use codex_app_server_protocol::ConfigWriteResponse;
use codex_app_server_protocol::ExternalAgentConfigDetectParams;
use codex_app_server_protocol::ExternalAgentConfigDetectResponse;
use codex_app_server_protocol::ExternalAgentConfigMigrationItem;
use codex_app_server_protocol::GetAccountRateLimitsResponse;
use codex_app_server_protocol::ListMcpServerStatusParams;
use codex_app_server_protocol::ListMcpServerStatusResponse;
use codex_app_server_protocol::LoginAccountParams;
use codex_app_server_protocol::LoginAccountResponse;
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
use codex_app_server_protocol::QueuedSubmission;
use codex_app_server_protocol::RequestId;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadGoalClearResponse;
use codex_app_server_protocol::ThreadGoalGetResponse;
use codex_app_server_protocol::ThreadGoalSetResponse;
use codex_app_server_protocol::ThreadGoalStatus;
use codex_app_server_protocol::ThreadListParams;
use codex_app_server_protocol::ThreadListResponse;
use codex_app_server_protocol::ThreadSettingsUpdateParams;
use codex_app_server_protocol::ThreadStartSource;
use codex_app_server_protocol::ThreadUsage;
use codex_app_server_protocol::TurnStartResponse;
use codex_app_server_protocol::TurnSteerResponse;
use codex_app_server_protocol::UserInput;
use codex_protocol::ThreadId;
use codex_protocol::config_types::CollaborationMode;
use codex_protocol::config_types::Personality;
use codex_protocol::config_types::ReasoningSummary;
use codex_protocol::openai_models::ReasoningEffort;
use codex_utils_absolute_path::AbsolutePathBuf;
use color_eyre::Result;
use std::path::PathBuf;
use tokio::task::JoinHandle;
use uuid::Uuid;

mod app_server;

#[derive(Debug)]
pub(super) struct ThreadRehydration {
    pub(super) thread: Thread,
    pub(super) timeline: Option<crate::app_server_session::ThreadTimeline>,
    pub(super) agent_history_task: Option<AgentHistoryTask>,
}

/// Backend operations the app shell drives through the app-server boundary.
///
/// Implementations should preserve app-server request semantics while allowing
/// the shell to be tested without a live server.
pub(super) trait AppShellBackend {
    fn workspace_request_in_background(
        &self,
        thread_id: ThreadId,
        request: super::workspace_requests::WorkspaceRequest,
    ) -> impl std::future::Future<Output = Result<super::workspace_requests::WorkspaceResponse>>
    + Send
    + 'static;

    /// Waits for the next server event while preserving its original ordering.
    fn next_event(&mut self) -> impl std::future::Future<Output = Option<AppServerEvent>> + Send;

    /// Keep new-session defaults synchronized with an account's refreshed model catalog.
    fn replace_available_models(&self, models: Vec<codex_protocol::openai_models::ModelPreset>);

    fn start_thread_with_session_start_source(
        &mut self,
        config: &Config,
        session_start_source: Option<ThreadStartSource>,
        model_provider_override: Option<&str>,
        workspace_roots: Option<&[std::path::PathBuf]>,
    ) -> impl std::future::Future<Output = Result<AppServerStartedThread>> + Send;

    fn start_new_thread_in_background(
        &mut self,
        config: &Config,
        provider: Option<&str>,
        workspace_roots: Option<&[std::path::PathBuf]>,
    ) -> impl std::future::Future<Output = Result<AppServerStartedThread>> + Send + 'static;

    fn resume_thread(
        &mut self,
        config: Config,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<AppServerStartedThread>> + Send;

    fn resume_thread_in_background(
        &self,
        config: Config,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<AppServerStartedThread>> + Send + 'static;

    fn fork_side_thread_in_background(
        &self,
        config: Config,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<AppServerStartedThread>> + Send + 'static;

    fn fork_thread(
        &mut self,
        config: Config,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<AppServerStartedThread>> + Send;

    fn fork_thread_before_turn(
        &mut self,
        config: Config,
        thread_id: ThreadId,
        before_turn_id: String,
        goal_continuation: ForkGoalContinuation,
    ) -> impl std::future::Future<Output = Result<AppServerStartedThread>> + Send;

    fn fork_thread_before_turn_in_background(
        &self,
        config: Config,
        thread_id: ThreadId,
        before_turn_id: String,
        goal_continuation: ForkGoalContinuation,
    ) -> impl std::future::Future<Output = Result<AppServerStartedThread>> + Send + 'static;

    fn thread_list(
        &mut self,
        params: ThreadListParams,
    ) -> impl std::future::Future<Output = Result<ThreadListResponse>> + Send;

    /// Starts a session-list lookup without borrowing the event-loop-owned backend.
    fn thread_list_in_background(
        &self,
        params: ThreadListParams,
    ) -> impl std::future::Future<Output = Result<ThreadListResponse>> + Send + 'static;

    fn agent_trace_in_background(
        &self,
        root: ThreadId,
        previous: std::sync::Arc<super::agent_trace::Trace>,
    ) -> impl std::future::Future<Output = Result<super::agent_trace::Trace>> + Send + 'static;

    /// Reads a complete thread transcript without borrowing the event-loop-owned backend.
    fn thread_read_full_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<Thread>> + Send + 'static;

    /// Reads metadata and a complete paginated transcript for shell rehydration.
    fn thread_rehydrate_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<ThreadRehydration>> + Send + 'static;

    /// Starts a lookup of Codex's account rate limits without borrowing the
    /// event-loop-owned backend.
    fn account_rate_limits_in_background(
        &self,
    ) -> impl std::future::Future<Output = Result<GetAccountRateLimitsResponse>> + Send + 'static;

    /// Starts a refresh of every harness's account limits. Each harness
    /// answers on its own; a backend that only speaks to Codex reports Codex.
    fn account_limits_refresh_in_background(
        &self,
    ) -> impl std::future::Future<Output = AccountLimitsRefresh> + Send + 'static {
        AccountLimitsRefresh::gather(
            self.account_rate_limits_in_background(),
            std::future::ready(None),
            std::future::ready(None),
            HARNESS_ANSWER_BUDGET,
        )
    }

    /// Starts a current-thread usage lookup without borrowing the event-loop-owned backend.
    fn thread_usage_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<Option<ThreadUsage>>> + Send + 'static;

    fn login_account(
        &mut self,
        params: LoginAccountParams,
    ) -> impl std::future::Future<Output = Result<LoginAccountResponse>> + Send;

    fn cancel_login_account(
        &mut self,
        login_id: String,
    ) -> impl std::future::Future<Output = Result<()>> + Send;

    fn logout_account(&mut self) -> impl std::future::Future<Output = Result<()>> + Send;

    fn thread_archive(
        &mut self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<()>> + Send;

    fn thread_unarchive(
        &mut self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<Thread>> + Send;

    fn thread_delete(
        &mut self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<()>> + Send;

    fn thread_delete_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<()>> + Send + 'static;

    fn thread_descendant_count_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<usize>> + Send + 'static;

    fn thread_set_name(
        &mut self,
        thread_id: ThreadId,
        name: String,
    ) -> impl std::future::Future<Output = Result<()>> + Send;

    fn thread_set_name_in_background(
        &self,
        thread_id: ThreadId,
        name: String,
    ) -> impl std::future::Future<Output = Result<()>> + Send + 'static;

    fn thread_goal_get(
        &mut self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<ThreadGoalGetResponse>> + Send;

    /// Starts a goal lookup without borrowing the event-loop-owned backend.
    fn thread_goal_get_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<ThreadGoalGetResponse>> + Send + 'static;

    fn thread_goal_set(
        &mut self,
        thread_id: ThreadId,
        objective: Option<String>,
        status: Option<ThreadGoalStatus>,
        token_budget: Option<Option<i64>>,
    ) -> impl std::future::Future<Output = Result<ThreadGoalSetResponse>> + Send;

    /// Resumes a goal without borrowing the event-loop-owned backend.
    fn resume_usage_limited_goal_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<ThreadGoalSetResponse>> + Send + 'static;

    fn thread_goal_clear(
        &mut self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<ThreadGoalClearResponse>> + Send;

    fn write_config(
        &mut self,
        edits: Vec<ConfigEdit>,
    ) -> impl std::future::Future<Output = Result<ConfigWriteResponse>> + Send;

    fn persist_settings_update_in_background(
        &self,
        edits: Vec<ConfigEdit>,
        thread_update: Option<ThreadSettingsUpdateParams>,
    ) -> impl std::future::Future<Output = Result<()>> + Send + 'static;

    /// Persists the terminal client's theme in its local user config.
    ///
    /// Implementations must not route this write through a connected remote
    /// app server because the theme belongs to the client rendering the TUI.
    fn persist_app_theme_in_background(
        &self,
        config_path: AbsolutePathBuf,
        app_theme: TuiAppTheme,
    ) -> impl std::future::Future<Output = Result<()>> + Send + 'static;

    fn mcp_server_status_list(
        &mut self,
        params: ListMcpServerStatusParams,
    ) -> impl std::future::Future<Output = Result<ListMcpServerStatusResponse>> + Send;

    fn mcp_server_oauth_login(
        &mut self,
        params: McpServerOauthLoginParams,
    ) -> impl std::future::Future<Output = Result<McpServerOauthLoginResponse>> + Send;

    fn mcp_server_refresh(
        &mut self,
    ) -> impl std::future::Future<Output = Result<McpServerRefreshResponse>> + Send;

    fn mcp_server_write_config(
        &mut self,
        server_name: String,
        value: serde_json::Value,
        merge_strategy: MergeStrategy,
    ) -> impl std::future::Future<Output = Result<ConfigWriteResponse>> + Send;

    fn plugin_list(
        &mut self,
        params: PluginListParams,
    ) -> impl std::future::Future<Output = Result<PluginListResponse>> + Send;

    fn plugin_install(
        &mut self,
        params: PluginInstallParams,
    ) -> impl std::future::Future<Output = Result<PluginInstallResponse>> + Send;

    fn plugin_uninstall(
        &mut self,
        params: PluginUninstallParams,
    ) -> impl std::future::Future<Output = Result<PluginUninstallResponse>> + Send;

    fn plugin_set_enabled(
        &mut self,
        plugin_id: String,
        enabled: bool,
    ) -> impl std::future::Future<Output = Result<ConfigWriteResponse>> + Send;

    fn uses_remote_workspace(&self) -> bool;

    fn uses_embedded_app_server(&self) -> bool;

    fn external_agent_config_import_in_progress(&self) -> bool;

    fn external_agent_config_detect(
        &mut self,
        params: ExternalAgentConfigDetectParams,
    ) -> impl std::future::Future<Output = Result<ExternalAgentConfigDetectResponse>> + Send;

    fn external_agent_config_import(
        &mut self,
        migration_items: Vec<ExternalAgentConfigMigrationItem>,
    ) -> impl std::future::Future<Output = Result<()>> + Send;

    fn consume_external_agent_config_import_completion(&self) -> bool;

    fn turn_start(
        &mut self,
        params: AppShellTurnStart,
    ) -> impl std::future::Future<Output = Result<TurnStartResponse>> + Send;

    fn turn_start_in_background(
        &self,
        params: AppShellTurnStart,
    ) -> impl std::future::Future<Output = Result<TurnStartResponse>> + Send + 'static;

    fn thread_queue_list_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<Vec<QueuedSubmission>>> + Send + 'static;

    fn thread_queue_mutate_in_background(
        &self,
        thread_id: ThreadId,
        rpc: QueueRpc,
    ) -> impl std::future::Future<Output = Result<QueueRpcResponse>> + Send + 'static;

    fn thread_compact_start_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<()>> + Send + 'static;

    fn turn_interrupt(
        &mut self,
        thread_id: ThreadId,
        turn_id: String,
    ) -> impl std::future::Future<Output = std::result::Result<(), TypedRequestError>> + Send;

    fn turn_steer_in_background(
        &self,
        params: AppShellTurnSteer,
    ) -> impl std::future::Future<Output = Result<TurnSteerResponse>> + Send + 'static;

    fn turn_steer(
        &mut self,
        params: AppShellTurnSteer,
    ) -> impl std::future::Future<Output = std::result::Result<TurnSteerResponse, TypedRequestError>>
    + Send;

    fn app_server_request_handle(&self) -> Option<codex_app_server_client::AppServerRequestHandle> {
        None
    }

    /// The Claude Code host, for actions only Claude Code sessions have.
    fn claude_host(&self) -> Option<azel_claude_bridge::ClaudeHost> {
        None
    }

    /// The Antigravity host, for state only Antigravity sessions have.
    fn antigravity_host(&self) -> Option<azel_antigravity_bridge::AntigravityHost> {
        None
    }

    fn verify_user_in_background(
        &self,
        request_id: RequestId,
        params: codex_app_server_protocol::UserVerificationVerifyParams,
        cancelled: tokio_util::sync::CancellationToken,
    ) -> impl std::future::Future<
        Output = Result<codex_app_server_protocol::UserVerificationVerifyResponse>,
    > + Send
    + 'static;

    fn resolve_server_request(
        &self,
        request_id: RequestId,
        result: serde_json::Value,
    ) -> impl std::future::Future<Output = std::io::Result<()>> + Send;

    fn resolve_server_request_in_background(
        &self,
        request_id: RequestId,
        result: serde_json::Value,
    ) -> impl std::future::Future<Output = std::io::Result<()>> + Send + 'static;

    fn reject_server_request(
        &self,
        request_id: RequestId,
        error: codex_app_server_protocol::JSONRPCErrorError,
    ) -> impl std::future::Future<Output = std::io::Result<()>> + Send;

    fn unsubscribe_thread(
        &mut self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<()>> + Send;

    fn unsubscribe_threads(
        &self,
        thread_ids: Vec<ThreadId>,
    ) -> impl std::future::Future<Output = ()> + Send;

    /// Starts best-effort subscription cleanup without blocking the shell event loop.
    fn unsubscribe_threads_in_background(&self, thread_ids: Vec<ThreadId>) -> JoinHandle<()>;

    fn shutdown(self) -> impl std::future::Future<Output = std::io::Result<()>> + Send
    where
        Self: Sized;
}

pub(super) fn app_shell_request_id(prefix: &str) -> RequestId {
    RequestId::String(format!("{prefix}-{}", Uuid::new_v4()))
}

#[derive(Debug, Clone)]
pub(super) struct AppShellTurnStart {
    pub(super) cyber_access_program: Option<codex_protocol::turn_input::CyberAccessProgram>,
    pub(super) thread_id: ThreadId,
    pub(super) client_user_message_id: String,
    pub(super) items: Vec<UserInput>,
    pub(super) cwd: PathBuf,
    pub(super) permissions_override: TurnPermissionsOverride,
    pub(super) workspace_roots: Vec<codex_utils_path_uri::LegacyAppPathString>,
    pub(super) model: String,
    pub(super) effort: Option<ReasoningEffort>,
    pub(super) summary: Option<ReasoningSummary>,
    pub(super) service_tier: Option<Option<String>>,
    pub(super) collaboration_mode: Option<CollaborationMode>,
    pub(super) personality: Option<Personality>,
    pub(super) output_schema: Option<serde_json::Value>,
}

#[derive(Debug, Clone)]
pub(super) struct AppShellTurnSteer {
    pub(super) thread_id: ThreadId,
    pub(super) turn_id: String,
    pub(super) client_user_message_id: String,
    pub(super) items: Vec<UserInput>,
}

pub(super) async fn shutdown_app_shell_backend<S>(app_server: S) -> std::io::Result<()>
where
    S: AppShellBackend,
{
    app_server.shutdown().await
}
