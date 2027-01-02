//! Routes the shell's backend calls to Codex, Claude Code, or Antigravity.
//!
//! Each thread belongs to one harness. Calls that name a thread go to that
//! thread's harness; account, config, and workspace calls go to Codex, except
//! where a bridged harness has its own equivalent. Events from every harness
//! come out of one ordered stream, so the shell renders them the same way.
//!
//! This file is long because `AppShellBackend` must be implemented in one
//! block that lists every method. Keep each method a thin route: `routing`
//! decides which harness a call goes to, and bridged harness behavior belongs
//! in the other submodules (`claude_side`, `antigravity_side`,
//! `thread_lookup`, `thread_list`, the workspace modules) and in the bridge
//! crates.

mod antigravity_side;
mod antigravity_workspace;
mod claude_side;
mod routing;
#[cfg(test)]
mod thread_fixtures;
mod thread_list;
mod thread_lookup;
mod workspace;

use super::account_limits::AccountLimitsRefresh;
use super::account_limits::HARNESS_ANSWER_BUDGET;
use super::backend::AppShellBackend;
use super::backend::AppShellTurnStart;
use super::backend::AppShellTurnSteer;
use super::backend::ThreadRehydration;
use super::queued_messages::QueueRpc;
use super::queued_messages::QueueRpcResponse;
use super::workspace_requests::WorkspaceRequest;
use super::workspace_requests::WorkspaceResponse;
use crate::app_server_session::AppServerSession;
use crate::app_server_session::AppServerStartedThread;
use crate::app_server_session::ForkGoalContinuation;
use crate::app_theme::TuiAppTheme;
use crate::harness::Harness;
use crate::legacy_core::config::Config;
use antigravity_side::AntigravitySide;
use azel_antigravity_bridge::AntigravityHost;
use azel_claude_bridge::ClaudeHost;
use azel_claude_bridge::HostEvent;
use claude_side::ClaudeSide;
use codex_app_server_client::AppServerEvent;
use codex_app_server_client::TypedRequestError;
use codex_app_server_protocol::ConfigEdit;
use codex_app_server_protocol::ConfigWriteResponse;
use codex_app_server_protocol::ExternalAgentConfigDetectParams;
use codex_app_server_protocol::ExternalAgentConfigDetectResponse;
use codex_app_server_protocol::ExternalAgentConfigMigrationItem;
use codex_app_server_protocol::GetAccountRateLimitsResponse;
use codex_app_server_protocol::JSONRPCErrorError;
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
use codex_app_server_protocol::ServerNotification;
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
use codex_protocol::ThreadId;
use codex_utils_absolute_path::AbsolutePathBuf;
use color_eyre::Result;
use color_eyre::eyre::eyre;
use futures::TryFutureExt;
use futures::future::BoxFuture;
use routing::ThreadsByHarness;
use std::future::Future;
use tokio::sync::mpsc;
use tokio::task::JoinHandle;

/// Codex, Claude Code, and Antigravity behind one shell backend.
pub(super) struct HarnessBackend {
    codex: AppServerSession,
    claude: ClaudeSide,
    claude_events: mpsc::UnboundedReceiver<HostEvent>,
    antigravity: AntigravitySide,
    antigravity_events: mpsc::UnboundedReceiver<azel_antigravity_bridge::HostEvent>,
}

const CLAUDE_GOALS: &str = "Goals are not available in Claude Code sessions";
const ANTIGRAVITY_GOALS: &str = "Goals are not available in Antigravity sessions";
const ANTIGRAVITY_FORKS: &str = "Antigravity conversations cannot be forked from Azel yet";

impl HarnessBackend {
    pub(super) fn new(codex: AppServerSession, config: &Config) -> Self {
        let (host, claude_events) = ClaudeHost::new(&config.codex_home.join("azel"));
        let claude = ClaudeSide::new(host, config.cwd.clone());
        // Learn Claude Code's models and limits before the user switches to it.
        let warm = claude.clone();
        let cwd = config.cwd.clone();
        tokio::spawn(async move {
            if let Err(error) = warm.host.warm_up(&cwd).await {
                tracing::info!("Claude Code is unavailable: {error}");
            }
        });
        // Antigravity starts only when a session list or session needs it.
        let (host, antigravity_events) = AntigravityHost::new(&config.codex_home.join("azel"));
        let antigravity = AntigravitySide::new(host, config.cwd.clone());
        Self {
            codex,
            claude,
            claude_events,
            antigravity,
            antigravity_events,
        }
    }

    pub(super) fn codex(&self) -> &AppServerSession {
        &self.codex
    }

    fn translate_event(&self, event: HostEvent) -> AppServerEvent {
        match event {
            HostEvent::Notification(notification) => {
                if let ServerNotification::AccountRateLimitsUpdated(updated) = notification.as_ref()
                {
                    self.claude.host.note_rate_limits(&updated.rate_limits);
                }
                AppServerEvent::ServerNotification(notification)
            }
            HostEvent::Request(request) => AppServerEvent::ServerRequest(request),
        }
    }
}

impl AppShellBackend for HarnessBackend {
    fn workspace_request_in_background(
        &self,
        thread_id: ThreadId,
        request: WorkspaceRequest,
    ) -> impl Future<Output = Result<WorkspaceResponse>> + Send + 'static {
        let harness = routing::workspace_harness(&request, self.harness_of(thread_id));
        let answer: BoxFuture<'static, Result<WorkspaceResponse>> = match harness {
            Harness::ClaudeCode => Box::pin(workspace::claude_request(
                self.claude.clone(),
                thread_id,
                request,
            )),
            Harness::Antigravity => Box::pin(antigravity_workspace::antigravity_request(
                self.antigravity.clone(),
                thread_id,
                request,
            )),
            Harness::Codex => Box::pin(AppShellBackend::workspace_request_in_background(
                &self.codex,
                thread_id,
                request,
            )),
        };
        answer
    }

    async fn next_event(&mut self) -> Option<AppServerEvent> {
        tokio::select! {
            event = self.codex.next_event() => event,
            Some(event) = self.claude_events.recv() => Some(self.translate_event(event)),
            Some(event) = self.antigravity_events.recv() => Some(match event {
                azel_antigravity_bridge::HostEvent::Notification(notification) => {
                    AppServerEvent::ServerNotification(notification)
                }
                azel_antigravity_bridge::HostEvent::Request(request) => {
                    AppServerEvent::ServerRequest(request)
                }
            }),
        }
    }

    fn replace_available_models(&self, models: Vec<codex_protocol::openai_models::ModelPreset>) {
        // Bridged harness models never become defaults for new Codex sessions.
        let antigravity = self
            .antigravity
            .host
            .cached_catalog()
            .is_some_and(|catalog| {
                models
                    .iter()
                    .any(|model| catalog.model(&model.id).is_some())
            });
        if !antigravity
            && !models
                .iter()
                .any(|model| model.id == crate::harness::CLAUDE_DEFAULT_MODEL)
        {
            AppShellBackend::replace_available_models(&self.codex, models);
        }
    }

    async fn start_thread_with_session_start_source(
        &mut self,
        config: &Config,
        session_start_source: Option<ThreadStartSource>,
        model_provider_override: Option<&str>,
        workspace_roots: Option<&[std::path::PathBuf]>,
    ) -> Result<AppServerStartedThread> {
        match model_provider_override.map_or(Harness::Codex, Harness::of_provider) {
            Harness::ClaudeCode => self.claude.start(config, workspace_roots).await,
            Harness::Antigravity => self.antigravity.start(config, workspace_roots).await,
            Harness::Codex => {
                AppShellBackend::start_thread_with_session_start_source(
                    &mut self.codex,
                    config,
                    session_start_source,
                    model_provider_override,
                    workspace_roots,
                )
                .await
            }
        }
    }

    fn start_new_thread_in_background(
        &mut self,
        config: &Config,
        provider: Option<&str>,
        workspace_roots: Option<&[std::path::PathBuf]>,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + 'static {
        let started: BoxFuture<'static, Result<AppServerStartedThread>> =
            match provider.map_or(Harness::Codex, Harness::of_provider) {
                Harness::ClaudeCode => Box::pin(self.claude.start(config, workspace_roots)),
                Harness::Antigravity => Box::pin(self.antigravity.start(config, workspace_roots)),
                Harness::Codex => Box::pin(AppShellBackend::start_new_thread_in_background(
                    &mut self.codex,
                    config,
                    provider,
                    workspace_roots,
                )),
            };
        started
    }

    async fn resume_thread(
        &mut self,
        config: Config,
        thread_id: ThreadId,
    ) -> Result<AppServerStartedThread> {
        match self.harness_of(thread_id) {
            Harness::ClaudeCode => self.claude.resume(config, thread_id).await,
            Harness::Antigravity => self.antigravity.resume(config, thread_id).await,
            Harness::Codex => {
                AppShellBackend::resume_thread(&mut self.codex, config, thread_id).await
            }
        }
    }

    fn resume_thread_in_background(
        &self,
        config: Config,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + 'static {
        self.route(
            thread_id,
            config,
            |claude, config| claude.resume(config, thread_id),
            |side, config| side.resume(config, thread_id),
            |codex, config| AppShellBackend::resume_thread_in_background(codex, config, thread_id),
        )
    }

    fn fork_side_thread_in_background(
        &self,
        config: Config,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + 'static {
        self.route(
            thread_id,
            config,
            |claude, config| claude.fork(config, thread_id, /*ephemeral*/ true),
            |_, _| std::future::ready(Err(eyre!(ANTIGRAVITY_FORKS))),
            |codex, config| {
                AppShellBackend::fork_side_thread_in_background(codex, config, thread_id)
            },
        )
    }

    async fn fork_thread(
        &mut self,
        config: Config,
        thread_id: ThreadId,
    ) -> Result<AppServerStartedThread> {
        match self.harness_of(thread_id) {
            Harness::ClaudeCode => {
                self.claude
                    .fork(config, thread_id, /*ephemeral*/ false)
                    .await
            }
            Harness::Antigravity => Err(eyre!(ANTIGRAVITY_FORKS)),
            Harness::Codex => {
                AppShellBackend::fork_thread(&mut self.codex, config, thread_id).await
            }
        }
    }

    async fn fork_thread_before_turn(
        &mut self,
        config: Config,
        thread_id: ThreadId,
        before_turn_id: String,
        goal_continuation: ForkGoalContinuation,
    ) -> Result<AppServerStartedThread> {
        match self.harness_of(thread_id) {
            Harness::ClaudeCode => {
                self.claude
                    .fork_before(config, thread_id, before_turn_id)
                    .await
            }
            Harness::Antigravity => Err(eyre!(ANTIGRAVITY_FORKS)),
            Harness::Codex => {
                AppShellBackend::fork_thread_before_turn(
                    &mut self.codex,
                    config,
                    thread_id,
                    before_turn_id,
                    goal_continuation,
                )
                .await
            }
        }
    }

    fn fork_thread_before_turn_in_background(
        &self,
        config: Config,
        thread_id: ThreadId,
        before_turn_id: String,
        goal_continuation: ForkGoalContinuation,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + 'static {
        self.route(
            thread_id,
            (config, before_turn_id),
            |claude, (config, before)| claude.fork_before(config, thread_id, before),
            |_, _| std::future::ready(Err(eyre!(ANTIGRAVITY_FORKS))),
            |codex, (config, before)| {
                AppShellBackend::fork_thread_before_turn_in_background(
                    codex,
                    config,
                    thread_id,
                    before,
                    goal_continuation,
                )
            },
        )
    }

    async fn thread_list(&mut self, params: ThreadListParams) -> Result<ThreadListResponse> {
        self.thread_list_in_background(params).await
    }

    fn thread_list_in_background(
        &self,
        params: ThreadListParams,
    ) -> impl Future<Output = Result<ThreadListResponse>> + Send + 'static {
        self.list_threads(params)
    }

    fn agent_trace_in_background(
        &self,
        root: ThreadId,
        previous: std::sync::Arc<super::agent_trace::Trace>,
    ) -> impl Future<Output = Result<super::agent_trace::Trace>> + Send + 'static {
        self.route_thread(
            root,
            |claude, root| {
                let claude = claude.clone();
                async move { claude.agent_trace(root).await }
            },
            // Antigravity reports no subagents over ACP.
            |_, _| std::future::ready(Ok(super::agent_trace::Trace::default())),
            |codex, root| AppShellBackend::agent_trace_in_background(codex, root, previous),
        )
    }

    fn thread_read_full_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<Thread>> + Send + 'static {
        self.route_thread(
            thread_id,
            ClaudeSide::read,
            AntigravitySide::read,
            AppShellBackend::thread_read_full_in_background,
        )
    }

    fn thread_rehydrate_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<ThreadRehydration>> + Send + 'static {
        self.route_thread(
            thread_id,
            |claude, id| claude.read(id).map_ok(bridged_rehydration),
            |side, id| side.read(id).map_ok(bridged_rehydration),
            AppShellBackend::thread_rehydrate_in_background,
        )
    }

    fn account_rate_limits_in_background(
        &self,
    ) -> impl Future<Output = Result<GetAccountRateLimitsResponse>> + Send + 'static {
        AppShellBackend::account_rate_limits_in_background(&self.codex)
    }

    fn account_limits_refresh_in_background(
        &self,
    ) -> impl Future<Output = AccountLimitsRefresh> + Send + 'static {
        let claude = self.claude.host.clone();
        let antigravity = self.antigravity.host.clone();
        AccountLimitsRefresh::gather(
            AppShellBackend::account_rate_limits_in_background(&self.codex),
            async move { claude.rate_limits().await.map(|limits| limits.overall) },
            async move { antigravity.rate_limits() },
            HARNESS_ANSWER_BUDGET,
        )
    }

    fn thread_usage_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<Option<ThreadUsage>>> + Send + 'static {
        self.route_thread(
            thread_id,
            |_, _| std::future::ready(Ok(None)),
            |_, _| std::future::ready(Ok(None)),
            AppShellBackend::thread_usage_in_background,
        )
    }

    async fn login_account(&mut self, params: LoginAccountParams) -> Result<LoginAccountResponse> {
        AppShellBackend::login_account(&mut self.codex, params).await
    }

    async fn cancel_login_account(&mut self, login_id: String) -> Result<()> {
        AppShellBackend::cancel_login_account(&mut self.codex, login_id).await
    }

    async fn logout_account(&mut self) -> Result<()> {
        AppShellBackend::logout_account(&mut self.codex).await
    }

    async fn thread_archive(&mut self, thread_id: ThreadId) -> Result<()> {
        match self.harness_of(thread_id) {
            Harness::ClaudeCode => Ok(self
                .claude
                .host
                .set_archived(&thread_id.to_string(), /*archived*/ true)?),
            Harness::Antigravity => Ok(self
                .antigravity
                .host
                .set_archived(&thread_id.to_string(), /*archived*/ true)?),
            Harness::Codex => AppShellBackend::thread_archive(&mut self.codex, thread_id).await,
        }
    }

    async fn thread_unarchive(&mut self, thread_id: ThreadId) -> Result<Thread> {
        match self.harness_of(thread_id) {
            Harness::ClaudeCode => {
                self.claude
                    .host
                    .set_archived(&thread_id.to_string(), /*archived*/ false)?;
                self.claude.read(thread_id).await
            }
            Harness::Antigravity => {
                self.antigravity
                    .host
                    .set_archived(&thread_id.to_string(), /*archived*/ false)?;
                self.antigravity.read(thread_id).await
            }
            Harness::Codex => AppShellBackend::thread_unarchive(&mut self.codex, thread_id).await,
        }
    }

    async fn thread_delete(&mut self, thread_id: ThreadId) -> Result<()> {
        self.thread_delete_in_background(thread_id).await
    }

    fn thread_delete_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<()>> + Send + 'static {
        self.route_thread(
            thread_id,
            |claude, id| {
                let host = claude.host.clone();
                async move { Ok(host.delete(&id.to_string()).await?) }
            },
            |side, id| {
                let host = side.host.clone();
                async move {
                    host.delete(&id.to_string()).await?;
                    Ok(())
                }
            },
            AppShellBackend::thread_delete_in_background,
        )
    }

    fn thread_descendant_count_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<usize>> + Send + 'static {
        self.route_thread(
            thread_id,
            |_, _| std::future::ready(Ok(0)),
            |_, _| std::future::ready(Ok(0)),
            AppShellBackend::thread_descendant_count_in_background,
        )
    }

    async fn thread_set_name(&mut self, thread_id: ThreadId, name: String) -> Result<()> {
        self.thread_set_name_in_background(thread_id, name).await
    }

    fn thread_set_name_in_background(
        &self,
        thread_id: ThreadId,
        name: String,
    ) -> impl Future<Output = Result<()>> + Send + 'static {
        self.route(
            thread_id,
            name,
            |claude, name| {
                let host = claude.host.clone();
                async move { Ok(host.rename(&thread_id.to_string(), name).await?) }
            },
            |_, _| {
                std::future::ready(Err(eyre!(
                    "Antigravity names its conversations itself; Azel cannot rename them"
                )))
            },
            |codex, name| AppShellBackend::thread_set_name_in_background(codex, thread_id, name),
        )
    }

    async fn thread_goal_get(&mut self, thread_id: ThreadId) -> Result<ThreadGoalGetResponse> {
        match self.harness_of(thread_id) {
            Harness::ClaudeCode | Harness::Antigravity => Ok(ThreadGoalGetResponse { goal: None }),
            Harness::Codex => AppShellBackend::thread_goal_get(&mut self.codex, thread_id).await,
        }
    }

    fn thread_goal_get_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<ThreadGoalGetResponse>> + Send + 'static {
        self.route_thread(
            thread_id,
            |_, _| std::future::ready(Ok(ThreadGoalGetResponse { goal: None })),
            |_, _| std::future::ready(Ok(ThreadGoalGetResponse { goal: None })),
            AppShellBackend::thread_goal_get_in_background,
        )
    }

    async fn thread_goal_set(
        &mut self,
        thread_id: ThreadId,
        objective: Option<String>,
        status: Option<ThreadGoalStatus>,
        token_budget: Option<Option<i64>>,
    ) -> Result<ThreadGoalSetResponse> {
        match self.harness_of(thread_id) {
            Harness::ClaudeCode => Err(eyre!(CLAUDE_GOALS)),
            Harness::Antigravity => Err(eyre!(ANTIGRAVITY_GOALS)),
            Harness::Codex => {
                AppShellBackend::thread_goal_set(
                    &mut self.codex,
                    thread_id,
                    objective,
                    status,
                    token_budget,
                )
                .await
            }
        }
    }

    fn resume_usage_limited_goal_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<ThreadGoalSetResponse>> + Send + 'static {
        self.route_thread(
            thread_id,
            |_, _| std::future::ready(Err(eyre!(CLAUDE_GOALS))),
            |_, _| std::future::ready(Err(eyre!(ANTIGRAVITY_GOALS))),
            AppShellBackend::resume_usage_limited_goal_in_background,
        )
    }

    async fn thread_goal_clear(&mut self, thread_id: ThreadId) -> Result<ThreadGoalClearResponse> {
        match self.harness_of(thread_id) {
            Harness::ClaudeCode | Harness::Antigravity => {
                Ok(ThreadGoalClearResponse { cleared: false })
            }
            Harness::Codex => AppShellBackend::thread_goal_clear(&mut self.codex, thread_id).await,
        }
    }

    async fn write_config(&mut self, edits: Vec<ConfigEdit>) -> Result<ConfigWriteResponse> {
        AppShellBackend::write_config(&mut self.codex, edits).await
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
                Box::pin(AppShellBackend::persist_settings_update_in_background(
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
        AppShellBackend::persist_app_theme_in_background(&self.codex, config_path, app_theme)
    }

    async fn mcp_server_status_list(
        &mut self,
        params: ListMcpServerStatusParams,
    ) -> Result<ListMcpServerStatusResponse> {
        AppShellBackend::mcp_server_status_list(&mut self.codex, params).await
    }

    async fn mcp_server_oauth_login(
        &mut self,
        params: McpServerOauthLoginParams,
    ) -> Result<McpServerOauthLoginResponse> {
        AppShellBackend::mcp_server_oauth_login(&mut self.codex, params).await
    }

    async fn mcp_server_refresh(&mut self) -> Result<McpServerRefreshResponse> {
        AppShellBackend::mcp_server_refresh(&mut self.codex).await
    }

    async fn mcp_server_write_config(
        &mut self,
        server_name: String,
        value: serde_json::Value,
        merge_strategy: MergeStrategy,
    ) -> Result<ConfigWriteResponse> {
        AppShellBackend::mcp_server_write_config(
            &mut self.codex,
            server_name,
            value,
            merge_strategy,
        )
        .await
    }

    async fn plugin_list(&mut self, params: PluginListParams) -> Result<PluginListResponse> {
        AppShellBackend::plugin_list(&mut self.codex, params).await
    }

    async fn plugin_install(
        &mut self,
        params: PluginInstallParams,
    ) -> Result<PluginInstallResponse> {
        AppShellBackend::plugin_install(&mut self.codex, params).await
    }

    async fn plugin_uninstall(
        &mut self,
        params: PluginUninstallParams,
    ) -> Result<PluginUninstallResponse> {
        AppShellBackend::plugin_uninstall(&mut self.codex, params).await
    }

    async fn plugin_set_enabled(
        &mut self,
        plugin_id: String,
        enabled: bool,
    ) -> Result<ConfigWriteResponse> {
        AppShellBackend::plugin_set_enabled(&mut self.codex, plugin_id, enabled).await
    }

    fn uses_remote_workspace(&self) -> bool {
        AppShellBackend::uses_remote_workspace(&self.codex)
    }

    fn uses_embedded_app_server(&self) -> bool {
        AppShellBackend::uses_embedded_app_server(&self.codex)
    }

    fn external_agent_config_import_in_progress(&self) -> bool {
        AppShellBackend::external_agent_config_import_in_progress(&self.codex)
    }

    async fn external_agent_config_detect(
        &mut self,
        params: ExternalAgentConfigDetectParams,
    ) -> Result<ExternalAgentConfigDetectResponse> {
        AppShellBackend::external_agent_config_detect(&mut self.codex, params).await
    }

    async fn external_agent_config_import(
        &mut self,
        migration_items: Vec<ExternalAgentConfigMigrationItem>,
    ) -> Result<()> {
        AppShellBackend::external_agent_config_import(&mut self.codex, migration_items).await
    }

    fn consume_external_agent_config_import_completion(&self) -> bool {
        AppShellBackend::consume_external_agent_config_import_completion(&self.codex)
    }

    async fn turn_start(&mut self, params: AppShellTurnStart) -> Result<TurnStartResponse> {
        self.turn_start_in_background(params).await
    }

    fn turn_start_in_background(
        &self,
        params: AppShellTurnStart,
    ) -> impl Future<Output = Result<TurnStartResponse>> + Send + 'static {
        self.route(
            params.thread_id,
            params,
            ClaudeSide::turn_start,
            AntigravitySide::turn_start,
            AppShellBackend::turn_start_in_background,
        )
    }

    fn thread_queue_list_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<Vec<QueuedSubmission>>> + Send + 'static {
        self.route_thread(
            thread_id,
            |claude, id| {
                std::future::ready(Ok(claude
                    .host
                    .queue_list(&id.to_string())
                    .unwrap_or_default()))
            },
            |side, id| {
                std::future::ready(Ok(side
                    .host
                    .queue_list(&id.to_string())
                    .unwrap_or_default()))
            },
            AppShellBackend::thread_queue_list_in_background,
        )
    }

    fn thread_queue_mutate_in_background(
        &self,
        thread_id: ThreadId,
        rpc: QueueRpc,
    ) -> impl Future<Output = Result<QueueRpcResponse>> + Send + 'static {
        self.route(
            thread_id,
            rpc,
            |claude, rpc| claude.queue(thread_id, rpc),
            |side, rpc| side.queue(thread_id, rpc),
            |codex, rpc| AppShellBackend::thread_queue_mutate_in_background(codex, thread_id, rpc),
        )
    }

    fn thread_compact_start_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<()>> + Send + 'static {
        self.route_thread(
            thread_id,
            |claude, id| {
                let host = claude.host.clone();
                async move { Ok(host.compact(&id.to_string()).await?) }
            },
            |side, id| {
                let host = side.host.clone();
                async move {
                    host.compact(&id.to_string()).await?;
                    Ok(())
                }
            },
            AppShellBackend::thread_compact_start_in_background,
        )
    }

    async fn turn_interrupt(
        &mut self,
        thread_id: ThreadId,
        turn_id: String,
    ) -> std::result::Result<(), TypedRequestError> {
        match self.harness_of(thread_id) {
            Harness::ClaudeCode => self
                .claude
                .host
                .interrupt(&thread_id.to_string())
                .await
                .map_err(|error| bridged_request_error("Claude turn interrupt", error)),
            Harness::Antigravity => self
                .antigravity
                .host
                .interrupt(&thread_id.to_string())
                .await
                .map_err(|error| bridged_request_error("Antigravity turn interrupt", error)),
            Harness::Codex => {
                AppShellBackend::turn_interrupt(&mut self.codex, thread_id, turn_id).await
            }
        }
    }

    fn turn_steer_in_background(
        &self,
        params: AppShellTurnSteer,
    ) -> impl Future<Output = Result<TurnSteerResponse>> + Send + 'static {
        self.route(
            params.thread_id,
            params,
            ClaudeSide::turn_steer,
            AntigravitySide::turn_steer,
            AppShellBackend::turn_steer_in_background,
        )
    }

    async fn turn_steer(
        &mut self,
        params: AppShellTurnSteer,
    ) -> std::result::Result<TurnSteerResponse, TypedRequestError> {
        match self.harness_of(params.thread_id) {
            Harness::ClaudeCode => self
                .claude
                .turn_steer(params)
                .await
                .map_err(|error| bridged_request_error("Claude turn steer", error)),
            Harness::Antigravity => self
                .antigravity
                .turn_steer(params)
                .await
                .map_err(|error| bridged_request_error("Antigravity turn steer", error)),
            Harness::Codex => AppShellBackend::turn_steer(&mut self.codex, params).await,
        }
    }

    fn app_server_request_handle(&self) -> Option<codex_app_server_client::AppServerRequestHandle> {
        AppShellBackend::app_server_request_handle(&self.codex)
    }

    fn claude_host(&self) -> Option<ClaudeHost> {
        Some(self.claude.host.clone())
    }

    fn antigravity_host(&self) -> Option<AntigravityHost> {
        Some(self.antigravity.host.clone())
    }

    fn verify_user_in_background(
        &self,
        request_id: RequestId,
        params: codex_app_server_protocol::UserVerificationVerifyParams,
        cancelled: tokio_util::sync::CancellationToken,
    ) -> impl Future<Output = Result<codex_app_server_protocol::UserVerificationVerifyResponse>>
    + Send
    + 'static {
        AppShellBackend::verify_user_in_background(&self.codex, request_id, params, cancelled)
    }

    async fn resolve_server_request(
        &self,
        request_id: RequestId,
        result: serde_json::Value,
    ) -> std::io::Result<()> {
        self.resolve_server_request_in_background(request_id, result)
            .await
    }

    fn resolve_server_request_in_background(
        &self,
        request_id: RequestId,
        result: serde_json::Value,
    ) -> impl Future<Output = std::io::Result<()>> + Send + 'static {
        let resolved: BoxFuture<'static, std::io::Result<()>> =
            match routing::request_harness(&request_id) {
                Harness::ClaudeCode => {
                    let host = self.claude.host.clone();
                    Box::pin(async move {
                        host.resolve(&request_id, result)
                            .await
                            .map_err(std::io::Error::other)
                    })
                }
                Harness::Antigravity => {
                    let host = self.antigravity.host.clone();
                    Box::pin(async move {
                        host.resolve(&request_id, result)
                            .await
                            .map_err(std::io::Error::other)
                    })
                }
                Harness::Codex => Box::pin(AppShellBackend::resolve_server_request_in_background(
                    &self.codex,
                    request_id,
                    result,
                )),
            };
        resolved
    }

    async fn reject_server_request(
        &self,
        request_id: RequestId,
        error: JSONRPCErrorError,
    ) -> std::io::Result<()> {
        match routing::request_harness(&request_id) {
            Harness::ClaudeCode => self
                .claude
                .host
                .reject(&request_id, error.message)
                .await
                .map_err(std::io::Error::other),
            Harness::Antigravity => self
                .antigravity
                .host
                .reject(&request_id)
                .await
                .map_err(std::io::Error::other),
            Harness::Codex => {
                AppShellBackend::reject_server_request(&self.codex, request_id, error).await
            }
        }
    }

    async fn unsubscribe_thread(&mut self, thread_id: ThreadId) -> Result<()> {
        match self.harness_of(thread_id) {
            Harness::ClaudeCode => {
                self.claude.host.close(&thread_id.to_string()).await;
                Ok(())
            }
            Harness::Antigravity => {
                self.antigravity.host.release(&thread_id.to_string()).await;
                Ok(())
            }
            Harness::Codex => AppShellBackend::unsubscribe_thread(&mut self.codex, thread_id).await,
        }
    }

    async fn unsubscribe_threads(&self, thread_ids: Vec<ThreadId>) {
        let ThreadsByHarness {
            codex,
            claude,
            antigravity,
        } = self.owners().group(thread_ids);
        for id in claude {
            self.claude.host.close(&id.to_string()).await;
        }
        for id in antigravity {
            self.antigravity.host.release(&id.to_string()).await;
        }
        AppShellBackend::unsubscribe_threads(&self.codex, codex).await;
    }

    fn unsubscribe_threads_in_background(&self, thread_ids: Vec<ThreadId>) -> JoinHandle<()> {
        let ThreadsByHarness {
            codex,
            claude,
            antigravity,
        } = self.owners().group(thread_ids);
        let host = self.claude.host.clone();
        let antigravity_host = self.antigravity.host.clone();
        let codex = AppShellBackend::unsubscribe_threads_in_background(&self.codex, codex);
        tokio::spawn(async move {
            for id in claude {
                host.close(&id.to_string()).await;
            }
            for id in antigravity {
                antigravity_host.release(&id.to_string()).await;
            }
            let _ = codex.await;
        })
    }

    async fn shutdown(self) -> std::io::Result<()> {
        self.claude.host.shutdown().await;
        self.antigravity.host.shutdown().await;
        AppShellBackend::shutdown(self.codex).await
    }
}

/// What the shell reloads of a bridged session: its thread, which already
/// carries every turn.
fn bridged_rehydration(thread: Thread) -> ThreadRehydration {
    ThreadRehydration {
        thread,
        timeline: None,
        agent_history_task: None,
    }
}

/// A failed bridged harness call, in the shape of a failed app-server request.
fn bridged_request_error(method: &str, error: impl std::fmt::Display) -> TypedRequestError {
    TypedRequestError::Transport {
        method: method.to_string(),
        source: std::io::Error::other(error.to_string()),
    }
}

#[cfg(test)]
#[path = "harness_backend_tests.rs"]
mod tests;
