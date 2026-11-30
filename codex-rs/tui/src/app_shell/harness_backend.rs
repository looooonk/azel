//! Routes the shell's backend calls to Codex or Claude Code.
//!
//! Each thread belongs to one harness. Calls that name a thread go to that
//! thread's harness; account, config, and workspace calls go to Codex, except
//! where Claude Code has its own equivalent. Events from both harnesses come
//! out of one ordered stream, so the shell renders them the same way.

mod claude_side;
mod thread_list;

use super::backend::AppShellBackend;
use super::backend::AppShellTurnStart;
use super::backend::AppShellTurnSteer;
use super::backend::ThreadRehydration;
use super::queued_messages::QueueRpc;
use super::queued_messages::QueueRpcResponse;
use super::workspace_requests::AccountCommand;
use super::workspace_requests::WorkspaceRequest;
use super::workspace_requests::WorkspaceResponse;
use crate::app_server_session::AppServerSession;
use crate::app_server_session::AppServerStartedThread;
use crate::app_server_session::ForkGoalContinuation;
use crate::app_theme::TuiAppTheme;
use crate::harness::claude_model_presets;
use crate::legacy_core::config::Config;
use azel_claude_bridge::CLAUDE_LIMIT_ID;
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

    pub(super) fn codex_mut(&mut self) -> &mut AppServerSession {
        &mut self.codex
    }

    fn is_claude(&self, thread_id: ThreadId) -> bool {
        self.claude.owns(thread_id)
    }

    fn is_claude_id(&self, thread_id: &str) -> bool {
        ThreadId::from_string(thread_id).is_ok_and(|id| self.is_claude(id))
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

fn unsupported<T>(what: &str) -> Result<T> {
    Err(eyre!("{what} is not available in Claude Code sessions"))
}

impl AppShellBackend for HarnessBackend {
    fn workspace_request_in_background(
        &self,
        thread_id: ThreadId,
        request: WorkspaceRequest,
    ) -> impl Future<Output = Result<WorkspaceResponse>> + Send + 'static {
        let claude = self.claude.clone();
        let codex = match &request {
            WorkspaceRequest::Account {
                command: AccountCommand::Refresh,
                provider,
            } if provider == CLAUDE_PROVIDER_ID => None,
            WorkspaceRequest::Archive
            | WorkspaceRequest::Rename(_)
            | WorkspaceRequest::Plan(_)
            | WorkspaceRequest::Background
            | WorkspaceRequest::Clean
                if self.is_claude(thread_id) =>
            {
                None
            }
            _ => Some(AppShellBackend::workspace_request_in_background(
                &self.codex,
                thread_id,
                request.clone(),
            )),
        };
        async move {
            if let Some(codex) = codex {
                return codex.await;
            }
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
                WorkspaceRequest::Background => Ok(WorkspaceResponse::Report(
                    "Background tasks",
                    claude_side::describe_tasks(&claude.host.background_tasks(&id)),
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
        project: Option<&codex_app_server_protocol::Project>,
    ) -> Result<AppServerStartedThread> {
        if model_provider_override == Some(CLAUDE_PROVIDER_ID) {
            return self.claude.start(config).await;
        }
        AppShellBackend::start_thread_with_session_start_source(
            &mut self.codex,
            config,
            session_start_source,
            model_provider_override,
            project,
        )
        .await
    }

    fn start_new_thread_in_background(
        &mut self,
        config: &Config,
        provider: Option<&str>,
        project: Option<&codex_app_server_protocol::Project>,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + 'static {
        let claude = (provider == Some(CLAUDE_PROVIDER_ID)).then(|| self.claude.start(config));
        let codex = claude.is_none().then(|| {
            AppShellBackend::start_new_thread_in_background(
                &mut self.codex,
                config,
                provider,
                project,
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
        project: Option<codex_app_server_protocol::Project>,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + 'static {
        let claude = self
            .is_claude(thread_id)
            .then(|| self.claude.resume(config.clone(), thread_id));
        let codex = claude.is_none().then(|| {
            AppShellBackend::resume_thread_in_background(&self.codex, config, thread_id, project)
        });
        either(claude, codex)
    }

    fn fork_side_thread_in_background(
        &self,
        config: Config,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + 'static {
        let claude = self
            .is_claude(thread_id)
            .then(|| self.claude.fork(config.clone(), thread_id));
        let codex = claude.is_none().then(|| {
            AppShellBackend::fork_side_thread_in_background(&self.codex, config, thread_id)
        });
        either(claude, codex)
    }

    async fn fork_thread(
        &mut self,
        config: Config,
        thread_id: ThreadId,
    ) -> Result<AppServerStartedThread> {
        if self.is_claude(thread_id) {
            return self.claude.fork(config, thread_id).await;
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
            return unsupported("Forking from an earlier turn");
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
        let codex = (!self.is_claude(thread_id)).then(|| {
            AppShellBackend::fork_thread_before_turn_in_background(
                &self.codex,
                config,
                thread_id,
                before_turn_id,
                goal_continuation,
            )
        });
        async move {
            match codex {
                Some(codex) => codex.await,
                None => unsupported("Forking from an earlier turn"),
            }
        }
    }

    async fn thread_list(&mut self, params: ThreadListParams) -> Result<ThreadListResponse> {
        self.thread_list_in_background(params).await
    }

    fn thread_list_in_background(
        &self,
        params: ThreadListParams,
    ) -> impl Future<Output = Result<ThreadListResponse>> + Send + 'static {
        let cursor = thread_list::MergedCursor::parse(params.cursor.as_deref());
        let codex = (!cursor.codex_done).then(|| {
            let mut codex_params = params.clone();
            codex_params.cursor = cursor.codex.clone();
            AppShellBackend::thread_list_in_background(&self.codex, codex_params)
        });
        let claude = thread_list::includes_claude(&params).then(|| self.claude.clone());
        async move {
            let codex_page = match codex {
                Some(codex) => Some(codex.await?),
                None => None,
            };
            let claude_threads = match claude {
                Some(claude) => {
                    let archived = params.archived.unwrap_or(false);
                    match claude
                        .host
                        .list_threads(archived, params.search_term.clone(), claude.fallback_cwd())
                        .await
                    {
                        Ok(threads) => {
                            for thread in &threads {
                                claude.remember(&thread.id);
                            }
                            thread_list::filter_claude(&params, threads)
                        }
                        Err(error) => {
                            tracing::warn!("could not list Claude Code sessions: {error}");
                            Vec::new()
                        }
                    }
                }
                None => Vec::new(),
            };
            Ok(thread_list::merge_page(
                &params,
                &cursor,
                codex_page,
                &claude_threads,
            ))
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
                (Some(claude), _) => {
                    let id = root.to_string();
                    let opened = claude.host.read_thread(&id, claude.fallback_cwd()).await?;
                    let mut thread = opened.thread;
                    thread.turns = opened.turns;
                    let subagents: Vec<Thread> = claude
                        .host
                        .subagent_threads(&id)
                        .await
                        .into_iter()
                        .map(|subagent| {
                            claude.remember(&subagent.thread.id);
                            let mut thread = subagent.thread;
                            thread.turns = subagent.turns;
                            thread
                        })
                        .collect();
                    Ok(super::agent_trace::claude_trace(&thread, &subagents))
                }
                (None, Some(codex)) => codex.await,
                (None, None) => Ok(super::agent_trace::Trace::default()),
            }
        }
    }

    fn thread_read_full_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<Thread>> + Send + 'static {
        let claude = self
            .is_claude(thread_id)
            .then(|| self.claude.read(thread_id));
        let codex = claude
            .is_none()
            .then(|| AppShellBackend::thread_read_full_in_background(&self.codex, thread_id));
        either(claude, codex)
    }

    fn thread_rehydrate_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<ThreadRehydration>> + Send + 'static {
        let claude = self
            .is_claude(thread_id)
            .then(|| self.claude.read(thread_id));
        let codex = claude
            .is_none()
            .then(|| AppShellBackend::thread_rehydrate_in_background(&self.codex, thread_id));
        async move {
            match (claude, codex) {
                (Some(claude), _) => Ok(ThreadRehydration {
                    thread: claude.await?,
                    timeline: None,
                    agent_history_task: None,
                }),
                (None, Some(codex)) => codex.await,
                (None, None) => Err(eyre!("no harness owns this session")),
            }
        }
    }

    fn account_rate_limits_in_background(
        &self,
    ) -> impl Future<Output = Result<GetAccountRateLimitsResponse>> + Send + 'static {
        let codex = AppShellBackend::account_rate_limits_in_background(&self.codex);
        let host = self.claude.host.clone();
        async move {
            let (codex, claude) = tokio::join!(codex, host.rate_limits());
            let mut response = codex?;
            if let Some(claude) = claude {
                response
                    .rate_limits_by_limit_id
                    .get_or_insert_with(Default::default)
                    .insert(CLAUDE_LIMIT_ID.to_string(), claude);
            }
            Ok(response)
        }
    }

    fn thread_usage_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<Option<ThreadUsage>>> + Send + 'static {
        let codex = (!self.is_claude(thread_id))
            .then(|| AppShellBackend::thread_usage_in_background(&self.codex, thread_id));
        async move {
            match codex {
                Some(codex) => codex.await,
                None => Ok(None),
            }
        }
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
        let claude = self.is_claude(thread_id).then(|| self.claude.host.clone());
        let codex = claude
            .is_none()
            .then(|| AppShellBackend::thread_delete_in_background(&self.codex, thread_id));
        async move {
            match (claude, codex) {
                (Some(host), _) => Ok(host.delete(&thread_id.to_string()).await?),
                (None, Some(codex)) => codex.await,
                (None, None) => Err(eyre!("no harness owns this session")),
            }
        }
    }

    fn thread_descendant_count_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<usize>> + Send + 'static {
        let codex = (!self.is_claude(thread_id)).then(|| {
            AppShellBackend::thread_descendant_count_in_background(&self.codex, thread_id)
        });
        async move {
            match codex {
                Some(codex) => codex.await,
                None => Ok(0),
            }
        }
    }

    async fn thread_set_name(&mut self, thread_id: ThreadId, name: String) -> Result<()> {
        self.thread_set_name_in_background(thread_id, name).await
    }

    fn thread_set_name_in_background(
        &self,
        thread_id: ThreadId,
        name: String,
    ) -> impl Future<Output = Result<()>> + Send + 'static {
        let claude = self.is_claude(thread_id).then(|| self.claude.host.clone());
        let codex = claude.is_none().then(|| {
            AppShellBackend::thread_set_name_in_background(&self.codex, thread_id, name.clone())
        });
        async move {
            match (claude, codex) {
                (Some(host), _) => Ok(host.rename(&thread_id.to_string(), name).await?),
                (None, Some(codex)) => codex.await,
                (None, None) => Err(eyre!("no harness owns this session")),
            }
        }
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
        let codex = (!self.is_claude(thread_id))
            .then(|| AppShellBackend::thread_goal_get_in_background(&self.codex, thread_id));
        async move {
            match codex {
                Some(codex) => codex.await,
                None => Ok(ThreadGoalGetResponse { goal: None }),
            }
        }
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
        let codex = (!self.is_claude(thread_id)).then(|| {
            AppShellBackend::resume_usage_limited_goal_in_background(&self.codex, thread_id)
        });
        async move {
            match codex {
                Some(codex) => codex.await,
                None => Err(eyre!(CLAUDE_GOALS)),
            }
        }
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
        let claude = self.is_claude(thread_id).then(|| {
            self.claude
                .host
                .queue_list(&thread_id.to_string())
                .unwrap_or_default()
        });
        let codex = claude
            .is_none()
            .then(|| AppShellBackend::thread_queue_list_in_background(&self.codex, thread_id));
        async move {
            match (claude, codex) {
                (Some(queued), _) => Ok(queued),
                (None, Some(codex)) => codex.await,
                (None, None) => Ok(Vec::new()),
            }
        }
    }

    fn thread_queue_mutate_in_background(
        &self,
        thread_id: ThreadId,
        rpc: QueueRpc,
    ) -> impl Future<Output = Result<QueueRpcResponse>> + Send + 'static {
        let claude = self
            .is_claude(thread_id)
            .then(|| self.claude.queue(thread_id, rpc.clone()));
        let codex = claude.is_none().then(|| {
            AppShellBackend::thread_queue_mutate_in_background(&self.codex, thread_id, rpc)
        });
        either(claude, codex)
    }

    fn thread_compact_start_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<()>> + Send + 'static {
        let claude = self.is_claude(thread_id).then(|| self.claude.host.clone());
        let codex = claude
            .is_none()
            .then(|| AppShellBackend::thread_compact_start_in_background(&self.codex, thread_id));
        async move {
            match (claude, codex) {
                (Some(host), _) => Ok(host.compact(&thread_id.to_string()).await?),
                (None, Some(codex)) => codex.await,
                (None, None) => Err(eyre!("no harness owns this session")),
            }
        }
    }

    async fn turn_interrupt(
        &mut self,
        thread_id: ThreadId,
        turn_id: String,
    ) -> std::result::Result<(), TypedRequestError> {
        if self.is_claude(thread_id) {
            if let Err(error) = self.claude.host.interrupt(&thread_id.to_string()).await {
                tracing::warn!("could not interrupt Claude Code: {error}");
            }
            return Ok(());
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
            let turn_id = params.turn_id.clone();
            return match self.claude.turn_steer(params).await {
                Ok(response) => Ok(response),
                Err(error) => {
                    tracing::warn!("could not steer Claude Code: {error}");
                    Ok(TurnSteerResponse { turn_id })
                }
            };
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
