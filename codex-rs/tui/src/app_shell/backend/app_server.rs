//! The app-server implementation of the shell backend.

use super::AppShellBackend;
use super::AppShellTurnStart;
use super::AppShellTurnSteer;
use super::ThreadRehydration;
use super::app_shell_request_id;
use crate::app_server_session::AppServerSession;
use crate::app_server_session::AppServerStartedThread;
use crate::app_server_session::ForkGoalContinuation;
use crate::app_server_session::spawn_resumed_agent_history;
use crate::app_shell::queued_messages::QueueRpc;
use crate::app_shell::queued_messages::QueueRpcResponse;
use crate::app_theme::TuiAppTheme;
use crate::config_update::write_config_batch;
use crate::legacy_core::config::Config;
use codex_app_server_client::AppServerEvent;
use codex_app_server_client::TypedRequestError;
use codex_app_server_protocol::ClientRequest;
use codex_app_server_protocol::ConfigEdit;
use codex_app_server_protocol::ConfigValueWriteParams;
use codex_app_server_protocol::ConfigWriteResponse;
use codex_app_server_protocol::ExternalAgentConfigDetectParams;
use codex_app_server_protocol::ExternalAgentConfigDetectResponse;
use codex_app_server_protocol::ExternalAgentConfigMigrationItem;
use codex_app_server_protocol::GetAccountRateLimitsResponse;
use codex_app_server_protocol::GetAccountTokenUsageParams;
use codex_app_server_protocol::GetAccountTokenUsageResponse;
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
use codex_app_server_protocol::ThreadGoalGetParams;
use codex_app_server_protocol::ThreadGoalGetResponse;
use codex_app_server_protocol::ThreadGoalSetParams;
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
use tokio::task::JoinHandle;
use uuid::Uuid;

impl AppShellBackend for AppServerSession {
    fn replace_available_models(&self, models: Vec<codex_protocol::openai_models::ModelPreset>) {
        AppServerSession::replace_available_models(self, models);
    }

    fn workspace_request_in_background(
        &self,
        thread_id: ThreadId,
        request: crate::app_shell::workspace_requests::WorkspaceRequest,
    ) -> impl std::future::Future<
        Output = Result<crate::app_shell::workspace_requests::WorkspaceResponse>,
    > + Send
    + 'static {
        crate::app_shell::workspace_requests::execute(self.request_handle(), thread_id, request)
    }

    async fn next_event(&mut self) -> Option<AppServerEvent> {
        AppServerSession::next_event(self).await
    }

    async fn start_thread_with_session_start_source(
        &mut self,
        config: &Config,
        session_start_source: Option<ThreadStartSource>,
        model_provider_override: Option<&str>,
        project: Option<&codex_app_server_protocol::Project>,
    ) -> Result<AppServerStartedThread> {
        AppServerSession::start_thread_with_session_start_source(
            self,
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
    ) -> impl std::future::Future<Output = Result<AppServerStartedThread>> + Send + 'static {
        self.start_prepared_thread(
            config,
            config.clone(),
            Some(ThreadStartSource::Clear),
            provider,
            project,
        )
    }

    async fn resume_thread(
        &mut self,
        config: Config,
        thread_id: ThreadId,
    ) -> Result<AppServerStartedThread> {
        AppServerSession::resume_thread(self, config, thread_id).await
    }

    fn resume_thread_in_background(
        &self,
        config: Config,
        thread_id: ThreadId,
        project: Option<codex_app_server_protocol::Project>,
    ) -> impl std::future::Future<Output = Result<AppServerStartedThread>> + Send + 'static {
        AppServerSession::resume_thread_in_background(self, config, thread_id, project)
    }

    fn fork_side_thread_in_background(
        &self,
        config: Config,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<AppServerStartedThread>> + Send + 'static {
        AppServerSession::fork_side_thread_in_background(self, config, thread_id)
    }

    async fn fork_thread(
        &mut self,
        config: Config,
        thread_id: ThreadId,
    ) -> Result<AppServerStartedThread> {
        AppServerSession::fork_thread(self, config, thread_id).await
    }

    async fn fork_thread_before_turn(
        &mut self,
        config: Config,
        thread_id: ThreadId,
        before_turn_id: String,
        goal_continuation: ForkGoalContinuation,
    ) -> Result<AppServerStartedThread> {
        AppServerSession::fork_thread_before_turn(
            self,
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
    ) -> impl std::future::Future<Output = Result<AppServerStartedThread>> + Send + 'static {
        AppServerSession::fork_thread_before_turn_in_background(
            self,
            config,
            thread_id,
            before_turn_id,
            goal_continuation,
        )
    }

    async fn thread_list(&mut self, params: ThreadListParams) -> Result<ThreadListResponse> {
        AppServerSession::thread_list(self, params).await
    }

    fn thread_list_in_background(
        &self,
        params: ThreadListParams,
    ) -> impl std::future::Future<Output = Result<ThreadListResponse>> + Send + 'static {
        let request_handle = AppServerSession::request_handle(self);
        crate::app_shell::sessions::load_page(params, move |params| {
            let handle = request_handle.clone();
            async move {
                Ok(handle
                    .request_typed(ClientRequest::ThreadList {
                        request_id: app_shell_request_id("app-shell-session-list"),
                        params,
                    })
                    .await?)
            }
        })
    }

    fn agent_trace_in_background(
        &self,
        root: ThreadId,
        previous: std::sync::Arc<crate::app_shell::agent_trace::Trace>,
    ) -> impl std::future::Future<Output = Result<crate::app_shell::agent_trace::Trace>> + Send + 'static
    {
        crate::app_shell::agent_trace::load(
            self.request_handle(),
            root,
            !self.uses_remote_workspace(),
            previous,
        )
    }

    fn thread_read_full_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<Thread>> + Send + 'static {
        let request_handle = AppServerSession::request_handle(self);
        crate::app_server_session::read_thread_history(request_handle, thread_id)
    }

    fn thread_rehydrate_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<ThreadRehydration>> + Send + 'static {
        let request_handle = AppServerSession::request_handle(self);
        async move {
            let thread =
                crate::app_server_session::read_thread_history(request_handle.clone(), thread_id)
                    .await?;
            let timeline =
                crate::app_server_session::load_thread_timeline(&request_handle, thread_id).await?;
            let agent_history_task = spawn_resumed_agent_history(
                request_handle,
                thread_id,
                thread.session_id.clone(),
                &thread.turns,
            );
            Ok(ThreadRehydration {
                thread,
                timeline,
                agent_history_task,
            })
        }
    }

    fn account_rate_limits_in_background(
        &self,
    ) -> impl std::future::Future<Output = Result<GetAccountRateLimitsResponse>> + Send + 'static
    {
        let request_handle = AppServerSession::request_handle(self);
        async move {
            request_handle
                .request_typed(ClientRequest::GetAccountRateLimits {
                    request_id: app_shell_request_id("app-shell-rate-limits"),
                    params: None,
                })
                .await
                .map_err(Into::into)
        }
    }

    fn thread_usage_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<Option<ThreadUsage>>> + Send + 'static {
        let request_handle = AppServerSession::request_handle(self);
        async move {
            request_handle
                .request_typed::<GetAccountTokenUsageResponse>(
                    ClientRequest::GetAccountTokenUsage {
                        request_id: app_shell_request_id("app-shell-thread-usage"),
                        params: Some(GetAccountTokenUsageParams {
                            thread_id: Some(thread_id.to_string()),
                        }),
                    },
                )
                .await
                .map(|response| response.thread_usage)
                .map_err(Into::into)
        }
    }

    async fn login_account(&mut self, params: LoginAccountParams) -> Result<LoginAccountResponse> {
        AppServerSession::login_account(self, params).await
    }

    async fn cancel_login_account(&mut self, login_id: String) -> Result<()> {
        AppServerSession::cancel_login_account(self, login_id).await?;
        Ok(())
    }

    async fn logout_account(&mut self) -> Result<()> {
        AppServerSession::logout_account(self).await
    }

    async fn thread_archive(&mut self, thread_id: ThreadId) -> Result<()> {
        AppServerSession::thread_archive(self, thread_id).await
    }

    async fn thread_unarchive(&mut self, thread_id: ThreadId) -> Result<Thread> {
        AppServerSession::thread_unarchive(self, thread_id).await
    }

    async fn thread_delete(&mut self, thread_id: ThreadId) -> Result<()> {
        AppServerSession::thread_delete(self, thread_id).await
    }

    fn thread_delete_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<()>> + Send + 'static {
        crate::app_shell::backend_background::delete_thread(
            AppServerSession::request_handle(self),
            thread_id,
        )
    }

    fn thread_descendant_count_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<usize>> + Send + 'static {
        crate::app_shell::backend_background::count_descendants(
            AppServerSession::request_handle(self),
            thread_id,
        )
    }

    async fn thread_set_name(&mut self, thread_id: ThreadId, name: String) -> Result<()> {
        AppServerSession::thread_set_name(self, thread_id, name).await
    }

    fn thread_set_name_in_background(
        &self,
        thread_id: ThreadId,
        name: String,
    ) -> impl std::future::Future<Output = Result<()>> + Send + 'static {
        crate::app_shell::backend_background::set_thread_name(
            AppServerSession::request_handle(self),
            thread_id,
            name,
        )
    }

    async fn thread_goal_get(&mut self, thread_id: ThreadId) -> Result<ThreadGoalGetResponse> {
        AppServerSession::thread_goal_get(self, thread_id).await
    }

    fn thread_goal_get_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<ThreadGoalGetResponse>> + Send + 'static {
        let request_handle = AppServerSession::request_handle(self);
        async move {
            request_handle
                .request_typed(ClientRequest::ThreadGoalGet {
                    request_id: app_shell_request_id("app-shell-goal"),
                    params: ThreadGoalGetParams {
                        thread_id: thread_id.to_string(),
                    },
                })
                .await
                .map_err(Into::into)
        }
    }

    async fn thread_goal_set(
        &mut self,
        thread_id: ThreadId,
        objective: Option<String>,
        status: Option<ThreadGoalStatus>,
        token_budget: Option<Option<i64>>,
    ) -> Result<ThreadGoalSetResponse> {
        AppServerSession::thread_goal_set(self, thread_id, objective, status, token_budget).await
    }

    fn resume_usage_limited_goal_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<ThreadGoalSetResponse>> + Send + 'static {
        let request_handle = AppServerSession::request_handle(self);
        async move {
            request_handle
                .request_typed(ClientRequest::ThreadGoalSet {
                    request_id: app_shell_request_id("app-shell-goal-rate-limit-recovery"),
                    params: ThreadGoalSetParams {
                        origin: Some(
                            codex_app_server_protocol::ThreadGoalMutationOrigin::Automatic,
                        ),
                        thread_id: thread_id.to_string(),
                        objective: None,
                        status: Some(ThreadGoalStatus::Active),
                        token_budget: None,
                    },
                })
                .await
                .map_err(Into::into)
        }
    }

    async fn thread_goal_clear(&mut self, thread_id: ThreadId) -> Result<ThreadGoalClearResponse> {
        AppServerSession::thread_goal_clear(self, thread_id).await
    }

    async fn write_config(&mut self, edits: Vec<ConfigEdit>) -> Result<ConfigWriteResponse> {
        write_config_batch(AppServerSession::request_handle(self), edits).await
    }

    fn persist_settings_update_in_background(
        &self,
        edits: Vec<ConfigEdit>,
        thread_update: Option<ThreadSettingsUpdateParams>,
    ) -> impl std::future::Future<Output = Result<()>> + Send + 'static {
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
    ) -> impl std::future::Future<Output = Result<()>> + Send + 'static {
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

    fn uses_remote_workspace(&self) -> bool {
        AppServerSession::uses_remote_workspace(self)
    }

    fn uses_embedded_app_server(&self) -> bool {
        AppServerSession::uses_embedded_app_server(self)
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

    async fn turn_start(&mut self, params: AppShellTurnStart) -> Result<TurnStartResponse> {
        crate::app_shell::backend_background::start_turn(self.request_handle(), params).await
    }

    fn turn_start_in_background(
        &self,
        params: AppShellTurnStart,
    ) -> impl std::future::Future<Output = Result<TurnStartResponse>> + Send + 'static {
        crate::app_shell::backend_background::start_turn(
            AppServerSession::request_handle(self),
            params,
        )
    }

    fn thread_queue_list_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<Vec<QueuedSubmission>>> + Send + 'static {
        crate::app_shell::backend_background::list_queued_messages(
            AppServerSession::request_handle(self),
            thread_id,
        )
    }

    fn thread_queue_mutate_in_background(
        &self,
        thread_id: ThreadId,
        rpc: QueueRpc,
    ) -> impl std::future::Future<Output = Result<QueueRpcResponse>> + Send + 'static {
        crate::app_shell::backend_background::mutate_queue(
            AppServerSession::request_handle(self),
            thread_id,
            rpc,
        )
    }

    fn thread_compact_start_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<()>> + Send + 'static {
        crate::app_shell::backend_background::compact_thread(
            AppServerSession::request_handle(self),
            thread_id,
        )
    }

    async fn turn_interrupt(
        &mut self,
        thread_id: ThreadId,
        turn_id: String,
    ) -> std::result::Result<(), TypedRequestError> {
        AppServerSession::turn_interrupt(self, thread_id, turn_id).await
    }

    fn turn_steer_in_background(
        &self,
        params: AppShellTurnSteer,
    ) -> impl std::future::Future<Output = Result<TurnSteerResponse>> + Send + 'static {
        let handle = self.request_handle();
        async move {
            Ok(handle
                .request_typed(codex_app_server_protocol::ClientRequest::TurnSteer {
                    request_id: app_shell_request_id("app-shell-turn-steer"),
                    params: codex_app_server_protocol::TurnSteerParams {
                        responsesapi_client_metadata_patch: None,
                        thread_id: params.thread_id.to_string(),
                        client_user_message_id: Some(params.client_user_message_id),
                        input: params.items,
                        expected_turn_id: params.turn_id,
                        responsesapi_client_metadata: None,
                        additional_context: None,
                    },
                })
                .await?)
        }
    }

    async fn turn_steer(
        &mut self,
        params: AppShellTurnSteer,
    ) -> std::result::Result<TurnSteerResponse, TypedRequestError> {
        AppServerSession::turn_steer(
            self,
            params.thread_id,
            params.turn_id,
            params.client_user_message_id,
            params.items,
        )
        .await
    }

    fn app_server_request_handle(&self) -> Option<codex_app_server_client::AppServerRequestHandle> {
        Some(AppServerSession::request_handle(self))
    }

    fn verify_user_in_background(
        &self,
        request_id: RequestId,
        params: codex_app_server_protocol::UserVerificationVerifyParams,
        cancelled: tokio_util::sync::CancellationToken,
    ) -> impl std::future::Future<
        Output = Result<codex_app_server_protocol::UserVerificationVerifyResponse>,
    > + Send
    + 'static {
        let handle = AppServerSession::request_handle(self);
        async move {
            let response = handle.request_typed(
                codex_app_server_protocol::ClientRequest::UserVerificationVerify {
                    request_id: request_id.clone(),
                    params,
                },
            );
            tokio::select! {
                biased;
                _ = cancelled.cancelled() => {
                    let _: std::result::Result<codex_app_server_protocol::UserVerificationCancelResponse, _> = handle.request_typed(codex_app_server_protocol::ClientRequest::UserVerificationCancel { request_id: RequestId::String(uuid::Uuid::new_v4().to_string()), params: codex_app_server_protocol::UserVerificationCancelParams { request_id } }).await;
                    Err(color_eyre::eyre::eyre!("device verification cancelled"))
                }
                result = response => Ok(result?),
            }
        }
    }

    async fn resolve_server_request(
        &self,
        request_id: RequestId,
        result: serde_json::Value,
    ) -> std::io::Result<()> {
        AppServerSession::resolve_server_request(self, request_id, result).await
    }

    fn resolve_server_request_in_background(
        &self,
        request_id: RequestId,
        result: serde_json::Value,
    ) -> impl std::future::Future<Output = std::io::Result<()>> + Send + 'static {
        let request_handle = AppServerSession::request_handle(self);
        async move {
            request_handle
                .resolve_server_request(request_id, result)
                .await
        }
    }

    async fn reject_server_request(
        &self,
        request_id: RequestId,
        error: codex_app_server_protocol::JSONRPCErrorError,
    ) -> std::io::Result<()> {
        AppServerSession::reject_server_request(self, request_id, error).await
    }

    async fn unsubscribe_thread(&mut self, thread_id: ThreadId) -> Result<()> {
        AppServerSession::thread_unsubscribe(self, thread_id).await
    }

    async fn unsubscribe_threads(&self, thread_ids: Vec<ThreadId>) {
        crate::app_shell::backend_cleanup::unsubscribe_threads(
            AppServerSession::request_handle(self),
            thread_ids,
        )
        .await;
    }

    fn unsubscribe_threads_in_background(&self, thread_ids: Vec<ThreadId>) -> JoinHandle<()> {
        let request_handle = AppServerSession::request_handle(self);
        tokio::spawn(crate::app_shell::backend_cleanup::unsubscribe_threads(
            request_handle,
            thread_ids,
        ))
    }

    async fn shutdown(self) -> std::io::Result<()> {
        AppServerSession::shutdown(self).await
    }
}
