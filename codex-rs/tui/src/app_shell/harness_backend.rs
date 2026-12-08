//! Routes the shell's backend calls to Codex or Claude Code.
//!
//! Each thread belongs to one harness. Calls that name a thread go to that
//! thread's harness; account, config, and workspace calls go to Codex, except
//! where Claude Code has its own equivalent. Events from both harnesses come
//! out of one ordered stream, so the shell renders them the same way.
//!
//! This file is long because `AppShellBackend` must be implemented in one
//! block that lists every method. Keep each method a thin route: Claude Code
//! behavior belongs in the submodules (`claude_side`, `thread_list`,
//! `workspace`) and in `azel-claude-bridge`.

mod claude_side;
mod thread_list;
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
use crate::legacy_core::config::Config;
use azel_claude_bridge::CLAUDE_PROVIDER_ID;
use azel_claude_bridge::ClaudeHost;
use azel_claude_bridge::HostEvent;
use azel_claude_bridge::is_claude_request;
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
use std::future::Future;
use tokio::sync::mpsc;
use tokio::task::JoinHandle;

/// Codex and Claude Code behind one shell backend.
pub(super) struct HarnessBackend {
    codex: AppServerSession,
    claude: ClaudeSide,
    claude_events: mpsc::UnboundedReceiver<HostEvent>,
}

const CLAUDE_GOALS: &str = "Goals are not available in Claude Code sessions";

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
        Self {
            codex,
            claude,
            claude_events,
        }
    }

    pub(super) fn codex(&self) -> &AppServerSession {
        &self.codex
    }

    /// Marks a stored session chosen at startup as a Claude Code session.
    ///
    /// The router knows the Claude Code sessions it has listed or started. One
    /// picked before the shell exists is neither, and its ID alone does not say
    /// which harness owns it.
    pub(super) fn remember_claude_session(&self, thread_id: ThreadId) {
        self.claude.remember(&thread_id.to_string());
    }

    fn is_claude(&self, thread_id: ThreadId) -> bool {
        self.claude.owns(thread_id)
    }

    fn is_claude_id(&self, thread_id: &str) -> bool {
        ThreadId::from_string(thread_id).is_ok_and(|id| self.is_claude(id))
    }

    /// Runs the Claude Code or the Codex version of a thread operation,
    /// whichever harness owns the thread.
    fn route<'a, T, Claude, Codex, ClaudeOp, CodexOp>(
        &'a self,
        thread_id: ThreadId,
        claude: ClaudeOp,
        codex: CodexOp,
    ) -> impl Future<Output = Result<T>> + Send + 'static + use<T, Claude, Codex, ClaudeOp, CodexOp>
    where
        T: Send + 'static,
        Claude: Future<Output = Result<T>> + Send + 'static,
        Codex: Future<Output = Result<T>> + Send + 'static,
        ClaudeOp: FnOnce(ClaudeSide) -> Claude,
        CodexOp: FnOnce(&'a AppServerSession) -> Codex,
    {
        let claude = self
            .is_claude(thread_id)
            .then(|| claude(self.claude.clone()));
        let codex = claude.is_none().then(|| codex(&self.codex));
        either(claude, codex)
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
        let claude = self.claude.clone();
        let codex =
            (!workspace::routes_to_claude(&request, self.is_claude(thread_id))).then(|| {
                AppShellBackend::workspace_request_in_background(
                    &self.codex,
                    thread_id,
                    request.clone(),
                )
            });
        async move {
            match codex {
                Some(codex) => codex.await,
                None => workspace::claude_request(claude, thread_id, request).await,
            }
        }
    }

    async fn next_event(&mut self) -> Option<AppServerEvent> {
        tokio::select! {
            event = self.codex.next_event() => event,
            Some(event) = self.claude_events.recv() => Some(self.translate_event(event)),
        }
    }

    fn replace_available_models(&self, models: Vec<codex_protocol::openai_models::ModelPreset>) {
        // Claude Code models never become defaults for new Codex sessions.
        if !models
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
        if model_provider_override == Some(CLAUDE_PROVIDER_ID) {
            return self.claude.start(config, workspace_roots).await;
        }
        AppShellBackend::start_thread_with_session_start_source(
            &mut self.codex,
            config,
            session_start_source,
            model_provider_override,
            workspace_roots,
        )
        .await
    }

    fn start_new_thread_in_background(
        &mut self,
        config: &Config,
        provider: Option<&str>,
        workspace_roots: Option<&[std::path::PathBuf]>,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + 'static {
        let claude = (provider == Some(CLAUDE_PROVIDER_ID))
            .then(|| self.claude.start(config, workspace_roots));
        let codex = claude.is_none().then(|| {
            AppShellBackend::start_new_thread_in_background(
                &mut self.codex,
                config,
                provider,
                workspace_roots,
            )
        });
        async move {
            match (claude, codex) {
                (Some(claude), _) => claude.await,
                (None, Some(codex)) => codex.await,
                (None, None) => Err(eyre!("no harness can start this session")),
            }
        }
    }

    async fn resume_thread(
        &mut self,
        config: Config,
        thread_id: ThreadId,
    ) -> Result<AppServerStartedThread> {
        if self.is_claude(thread_id) {
            return self.claude.resume(config, thread_id).await;
        }
        AppShellBackend::resume_thread(&mut self.codex, config, thread_id).await
    }

    fn resume_thread_in_background(
        &self,
        config: Config,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + 'static {
        let claude_config = config.clone();
        self.route(
            thread_id,
            move |claude| claude.resume(claude_config, thread_id),
            move |codex| AppShellBackend::resume_thread_in_background(codex, config, thread_id),
        )
    }

    fn fork_side_thread_in_background(
        &self,
        config: Config,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + 'static {
        let claude_config = config.clone();
        self.route(
            thread_id,
            move |claude| claude.fork(claude_config, thread_id, /*ephemeral*/ true),
            move |codex| AppShellBackend::fork_side_thread_in_background(codex, config, thread_id),
        )
    }

    async fn fork_thread(
        &mut self,
        config: Config,
        thread_id: ThreadId,
    ) -> Result<AppServerStartedThread> {
        if self.is_claude(thread_id) {
            return self
                .claude
                .fork(config, thread_id, /*ephemeral*/ false)
                .await;
        }
        AppShellBackend::fork_thread(&mut self.codex, config, thread_id).await
    }

    async fn fork_thread_before_turn(
        &mut self,
        config: Config,
        thread_id: ThreadId,
        before_turn_id: String,
        goal_continuation: ForkGoalContinuation,
    ) -> Result<AppServerStartedThread> {
        if self.is_claude(thread_id) {
            return self
                .claude
                .fork_before(config, thread_id, before_turn_id)
                .await;
        }
        AppShellBackend::fork_thread_before_turn(
            &mut self.codex,
            config,
            thread_id,
            before_turn_id,
            goal_continuation,
        )
        .await
    }

    fn fork_thread_before_turn_in_background(
        &self,
        config: Config,
        thread_id: ThreadId,
        before_turn_id: String,
        goal_continuation: ForkGoalContinuation,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + 'static {
        let claude = self.is_claude(thread_id).then(|| {
            self.claude
                .fork_before(config.clone(), thread_id, before_turn_id.clone())
        });
        let codex = claude.is_none().then(|| {
            AppShellBackend::fork_thread_before_turn_in_background(
                &self.codex,
                config,
                thread_id,
                before_turn_id,
                goal_continuation,
            )
        });
        either(claude, codex)
    }

    async fn thread_list(&mut self, params: ThreadListParams) -> Result<ThreadListResponse> {
        self.thread_list_in_background(params).await
    }

    fn thread_list_in_background(
        &self,
        params: ThreadListParams,
    ) -> impl Future<Output = Result<ThreadListResponse>> + Send + 'static {
        let claude = thread_list::includes_claude(&params).then(|| self.claude.clone());
        let only_claude = claude.is_some()
            && params.model_providers.as_deref().is_some_and(|providers| {
                !providers.is_empty() && providers.iter().all(|p| p == CLAUDE_PROVIDER_ID)
            });
        let cursor =
            thread_list::MergedCursor::parse(params.cursor.as_deref()).map(|mut cursor| {
                cursor.codex_done |= only_claude;
                cursor
            });
        let codex = cursor
            .as_ref()
            .ok()
            .filter(|cursor| !cursor.codex_done)
            .map(|cursor| {
                let mut codex_params = params.clone();
                codex_params.cursor = cursor.codex.clone();
                // Only a merged listing can leave a Codex page partly shown.
                if claude.is_some() {
                    codex_params.limit = Some(cursor.codex_request_limit(&params));
                }
                AppShellBackend::thread_list_in_background(&self.codex, codex_params)
            });
        async move {
            let cursor = cursor?;
            let Some(side) = claude else {
                // Preserve server order and both cursors for Codex-only queries.
                return codex
                    .ok_or_else(|| eyre!("The session cursor belongs to a different filter"))?
                    .await;
            };
            let codex_lookup = async {
                match codex {
                    Some(future) => tokio::time::timeout(std::time::Duration::from_secs(4), future)
                        .await?
                        .map(Some),
                    None => Ok(None),
                }
            };
            let claude_lookup = async {
                tokio::time::timeout(
                    std::time::Duration::from_secs(4),
                    thread_list::claude_threads(&side, &params),
                )
                .await?
            };
            let (codex, claude) = tokio::join!(codex_lookup, claude_lookup);
            let mut partial_error = None;
            let (codex_page, claude_threads) = match (codex, claude) {
                (Ok(page), Ok(rows)) => (page, Some(rows)),
                (Err(error), Ok(rows)) if !rows.is_empty() => {
                    tracing::warn!("could not list Codex sessions: {error}");
                    partial_error = Some(error);
                    (None, Some(rows))
                }
                (Ok(Some(page)), Err(error)) => {
                    tracing::warn!("could not list Claude sessions: {error}");
                    partial_error = Some(error);
                    (Some(page), None)
                }
                (Err(error), _) | (_, Err(error)) => return Err(error),
            };
            let page =
                thread_list::merge_page(&params, &cursor, codex_page, claude_threads.as_deref());
            if page.data.is_empty()
                && let Some(error) = partial_error
            {
                return Err(error);
            }
            Ok(page)
        }
    }

    fn agent_trace_in_background(
        &self,
        root: ThreadId,
        previous: std::sync::Arc<super::agent_trace::Trace>,
    ) -> impl Future<Output = Result<super::agent_trace::Trace>> + Send + 'static {
        let claude = self.is_claude(root).then(|| self.claude.clone());
        let codex = claude
            .is_none()
            .then(|| AppShellBackend::agent_trace_in_background(&self.codex, root, previous));
        async move {
            match (claude, codex) {
                (Some(claude), _) => claude.agent_trace(root).await,
                (None, Some(codex)) => codex.await,
                (None, None) => Ok(super::agent_trace::Trace::default()),
            }
        }
    }

    fn thread_read_full_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<Thread>> + Send + 'static {
        self.route(
            thread_id,
            move |claude| claude.read(thread_id),
            move |codex| AppShellBackend::thread_read_full_in_background(codex, thread_id),
        )
    }

    fn thread_rehydrate_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<ThreadRehydration>> + Send + 'static {
        self.route(
            thread_id,
            move |claude| async move {
                Ok(ThreadRehydration {
                    thread: claude.read(thread_id).await?,
                    timeline: None,
                    agent_history_task: None,
                })
            },
            move |codex| AppShellBackend::thread_rehydrate_in_background(codex, thread_id),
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
        let host = self.claude.host.clone();
        AccountLimitsRefresh::gather(
            AppShellBackend::account_rate_limits_in_background(&self.codex),
            async move { host.rate_limits().await.map(|limits| limits.overall) },
            HARNESS_ANSWER_BUDGET,
        )
    }

    fn thread_usage_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<Option<ThreadUsage>>> + Send + 'static {
        self.route(
            thread_id,
            move |_| std::future::ready(Ok(None)),
            move |codex| AppShellBackend::thread_usage_in_background(codex, thread_id),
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
        if self.is_claude(thread_id) {
            self.claude
                .host
                .set_archived(&thread_id.to_string(), /*archived*/ true)?;
            return Ok(());
        }
        AppShellBackend::thread_archive(&mut self.codex, thread_id).await
    }

    async fn thread_unarchive(&mut self, thread_id: ThreadId) -> Result<Thread> {
        if self.is_claude(thread_id) {
            self.claude
                .host
                .set_archived(&thread_id.to_string(), /*archived*/ false)?;
            return self.claude.read(thread_id).await;
        }
        AppShellBackend::thread_unarchive(&mut self.codex, thread_id).await
    }

    async fn thread_delete(&mut self, thread_id: ThreadId) -> Result<()> {
        self.thread_delete_in_background(thread_id).await
    }

    fn thread_delete_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<()>> + Send + 'static {
        self.route(
            thread_id,
            move |claude| async move { Ok(claude.host.delete(&thread_id.to_string()).await?) },
            move |codex| AppShellBackend::thread_delete_in_background(codex, thread_id),
        )
    }

    fn thread_descendant_count_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<usize>> + Send + 'static {
        self.route(
            thread_id,
            move |_| std::future::ready(Ok(0)),
            move |codex| AppShellBackend::thread_descendant_count_in_background(codex, thread_id),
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
        let claude_name = name.clone();
        self.route(
            thread_id,
            move |claude| async move {
                Ok(claude
                    .host
                    .rename(&thread_id.to_string(), claude_name)
                    .await?)
            },
            move |codex| AppShellBackend::thread_set_name_in_background(codex, thread_id, name),
        )
    }

    async fn thread_goal_get(&mut self, thread_id: ThreadId) -> Result<ThreadGoalGetResponse> {
        if self.is_claude(thread_id) {
            return Ok(ThreadGoalGetResponse { goal: None });
        }
        AppShellBackend::thread_goal_get(&mut self.codex, thread_id).await
    }

    fn thread_goal_get_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<ThreadGoalGetResponse>> + Send + 'static {
        self.route(
            thread_id,
            move |_| std::future::ready(Ok(ThreadGoalGetResponse { goal: None })),
            move |codex| AppShellBackend::thread_goal_get_in_background(codex, thread_id),
        )
    }

    async fn thread_goal_set(
        &mut self,
        thread_id: ThreadId,
        objective: Option<String>,
        status: Option<ThreadGoalStatus>,
        token_budget: Option<Option<i64>>,
    ) -> Result<ThreadGoalSetResponse> {
        if self.is_claude(thread_id) {
            return Err(eyre!(CLAUDE_GOALS));
        }
        AppShellBackend::thread_goal_set(
            &mut self.codex,
            thread_id,
            objective,
            status,
            token_budget,
        )
        .await
    }

    fn resume_usage_limited_goal_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<ThreadGoalSetResponse>> + Send + 'static {
        self.route(
            thread_id,
            move |_| std::future::ready(Err(eyre!(CLAUDE_GOALS))),
            move |codex| AppShellBackend::resume_usage_limited_goal_in_background(codex, thread_id),
        )
    }

    async fn thread_goal_clear(&mut self, thread_id: ThreadId) -> Result<ThreadGoalClearResponse> {
        if self.is_claude(thread_id) {
            return Ok(ThreadGoalClearResponse { cleared: false });
        }
        AppShellBackend::thread_goal_clear(&mut self.codex, thread_id).await
    }

    async fn write_config(&mut self, edits: Vec<ConfigEdit>) -> Result<ConfigWriteResponse> {
        AppShellBackend::write_config(&mut self.codex, edits).await
    }

    fn persist_settings_update_in_background(
        &self,
        edits: Vec<ConfigEdit>,
        thread_update: Option<ThreadSettingsUpdateParams>,
    ) -> impl Future<Output = Result<()>> + Send + 'static {
        // Claude Code choices are kept by Azel, never written to Codex's config.
        let claude = thread_update
            .as_ref()
            .filter(|update| self.is_claude_id(&update.thread_id))
            .cloned()
            .map(|update| self.claude.update_settings(update));
        let codex = claude.is_none().then(|| {
            AppShellBackend::persist_settings_update_in_background(
                &self.codex,
                edits,
                thread_update,
            )
        });
        either(claude, codex)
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
        let claude = self
            .is_claude(params.thread_id)
            .then(|| self.claude.turn_start(params.clone()));
        let codex = claude
            .is_none()
            .then(|| AppShellBackend::turn_start_in_background(&self.codex, params));
        either(claude, codex)
    }

    fn thread_queue_list_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<Vec<QueuedSubmission>>> + Send + 'static {
        self.route(
            thread_id,
            move |claude| {
                std::future::ready(Ok(claude
                    .host
                    .queue_list(&thread_id.to_string())
                    .unwrap_or_default()))
            },
            move |codex| AppShellBackend::thread_queue_list_in_background(codex, thread_id),
        )
    }

    fn thread_queue_mutate_in_background(
        &self,
        thread_id: ThreadId,
        rpc: QueueRpc,
    ) -> impl Future<Output = Result<QueueRpcResponse>> + Send + 'static {
        let claude_rpc = rpc.clone();
        self.route(
            thread_id,
            move |claude| claude.queue(thread_id, claude_rpc),
            move |codex| AppShellBackend::thread_queue_mutate_in_background(codex, thread_id, rpc),
        )
    }

    fn thread_compact_start_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<()>> + Send + 'static {
        self.route(
            thread_id,
            move |claude| async move { Ok(claude.host.compact(&thread_id.to_string()).await?) },
            move |codex| AppShellBackend::thread_compact_start_in_background(codex, thread_id),
        )
    }

    async fn turn_interrupt(
        &mut self,
        thread_id: ThreadId,
        turn_id: String,
    ) -> std::result::Result<(), TypedRequestError> {
        if self.is_claude(thread_id) {
            return self
                .claude
                .host
                .interrupt(&thread_id.to_string())
                .await
                .map_err(|error| TypedRequestError::Transport {
                    method: "Claude turn interrupt".into(),
                    source: std::io::Error::other(error.to_string()),
                });
        }
        AppShellBackend::turn_interrupt(&mut self.codex, thread_id, turn_id).await
    }

    fn turn_steer_in_background(
        &self,
        params: AppShellTurnSteer,
    ) -> impl Future<Output = Result<TurnSteerResponse>> + Send + 'static {
        let claude = self
            .is_claude(params.thread_id)
            .then(|| self.claude.turn_steer(params.clone()));
        let codex = claude
            .is_none()
            .then(|| AppShellBackend::turn_steer_in_background(&self.codex, params));
        either(claude, codex)
    }

    async fn turn_steer(
        &mut self,
        params: AppShellTurnSteer,
    ) -> std::result::Result<TurnSteerResponse, TypedRequestError> {
        if self.is_claude(params.thread_id) {
            return self.claude.turn_steer(params).await.map_err(|error| {
                TypedRequestError::Transport {
                    method: "Claude turn steer".into(),
                    source: std::io::Error::other(error.to_string()),
                }
            });
        }
        AppShellBackend::turn_steer(&mut self.codex, params).await
    }

    fn app_server_request_handle(&self) -> Option<codex_app_server_client::AppServerRequestHandle> {
        AppShellBackend::app_server_request_handle(&self.codex)
    }

    fn claude_host(&self) -> Option<ClaudeHost> {
        Some(self.claude.host.clone())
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
        let claude = is_claude_request(&request_id).then(|| self.claude.host.clone());
        let codex = claude.is_none().then(|| {
            AppShellBackend::resolve_server_request_in_background(
                &self.codex,
                request_id.clone(),
                result.clone(),
            )
        });
        async move {
            match (claude, codex) {
                (Some(host), _) => host
                    .resolve(&request_id, result)
                    .await
                    .map_err(std::io::Error::other),
                (None, Some(codex)) => codex.await,
                (None, None) => Ok(()),
            }
        }
    }

    async fn reject_server_request(
        &self,
        request_id: RequestId,
        error: JSONRPCErrorError,
    ) -> std::io::Result<()> {
        if is_claude_request(&request_id) {
            return self
                .claude
                .host
                .reject(&request_id, error.message)
                .await
                .map_err(std::io::Error::other);
        }
        AppShellBackend::reject_server_request(&self.codex, request_id, error).await
    }

    async fn unsubscribe_thread(&mut self, thread_id: ThreadId) -> Result<()> {
        if self.is_claude(thread_id) {
            self.claude.host.close(&thread_id.to_string()).await;
            return Ok(());
        }
        AppShellBackend::unsubscribe_thread(&mut self.codex, thread_id).await
    }

    async fn unsubscribe_threads(&self, thread_ids: Vec<ThreadId>) {
        let (claude, codex): (Vec<_>, Vec<_>) =
            thread_ids.into_iter().partition(|id| self.is_claude(*id));
        for id in claude {
            self.claude.host.close(&id.to_string()).await;
        }
        AppShellBackend::unsubscribe_threads(&self.codex, codex).await;
    }

    fn unsubscribe_threads_in_background(&self, thread_ids: Vec<ThreadId>) -> JoinHandle<()> {
        let (claude, codex): (Vec<_>, Vec<_>) =
            thread_ids.into_iter().partition(|id| self.is_claude(*id));
        let host = self.claude.host.clone();
        let codex = AppShellBackend::unsubscribe_threads_in_background(&self.codex, codex);
        tokio::spawn(async move {
            for id in claude {
                host.close(&id.to_string()).await;
            }
            let _ = codex.await;
        })
    }

    async fn shutdown(self) -> std::io::Result<()> {
        self.claude.host.shutdown().await;
        AppShellBackend::shutdown(self.codex).await
    }
}

/// Awaits whichever of two prepared futures exists.
async fn either<T>(
    claude: Option<impl Future<Output = Result<T>>>,
    codex: Option<impl Future<Output = Result<T>>>,
) -> Result<T> {
    match (claude, codex) {
        (Some(claude), _) => claude.await,
        (None, Some(codex)) => codex.await,
        (None, None) => Err(eyre!("no harness owns this session")),
    }
}
