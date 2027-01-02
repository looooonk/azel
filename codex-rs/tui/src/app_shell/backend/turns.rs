use super::app_shell_request_id;
use crate::app_server_session::AppServerSession;
use crate::app_server_session::TurnPermissionsOverride;
use crate::app_shell::queued_messages::QueueRpc;
use crate::app_shell::queued_messages::QueueRpcResponse;
use codex_app_server_client::TypedRequestError;
use codex_app_server_protocol::ClientRequest;
use codex_app_server_protocol::QueuedSubmission;
use codex_app_server_protocol::ThreadGoalClearResponse;
use codex_app_server_protocol::ThreadGoalGetParams;
use codex_app_server_protocol::ThreadGoalGetResponse;
use codex_app_server_protocol::ThreadGoalSetParams;
use codex_app_server_protocol::ThreadGoalSetResponse;
use codex_app_server_protocol::ThreadGoalStatus;
use codex_app_server_protocol::TurnStartResponse;
use codex_app_server_protocol::TurnSteerResponse;
use codex_app_server_protocol::UserInput;
use codex_protocol::ThreadId;
use codex_protocol::config_types::CollaborationMode;
use codex_protocol::config_types::Personality;
use codex_protocol::config_types::ReasoningSummary;
use codex_protocol::openai_models::ReasoningEffort;
use color_eyre::Result;
use std::future::Future;
use std::path::PathBuf;

#[derive(Debug, Clone)]
pub(in crate::app_shell) struct AppShellTurnStart {
    pub(in crate::app_shell) cyber_access_program:
        Option<codex_protocol::turn_input::CyberAccessProgram>,
    pub(in crate::app_shell) thread_id: ThreadId,
    pub(in crate::app_shell) client_user_message_id: String,
    pub(in crate::app_shell) items: Vec<UserInput>,
    pub(in crate::app_shell) cwd: PathBuf,
    pub(in crate::app_shell) permissions_override: TurnPermissionsOverride,
    pub(in crate::app_shell) workspace_roots: Vec<codex_utils_path_uri::LegacyAppPathString>,
    pub(in crate::app_shell) model: String,
    pub(in crate::app_shell) effort: Option<ReasoningEffort>,
    pub(in crate::app_shell) summary: Option<ReasoningSummary>,
    pub(in crate::app_shell) service_tier: Option<Option<String>>,
    pub(in crate::app_shell) collaboration_mode: Option<CollaborationMode>,
    pub(in crate::app_shell) personality: Option<Personality>,
    pub(in crate::app_shell) output_schema: Option<serde_json::Value>,
}

#[derive(Debug, Clone)]
pub(in crate::app_shell) struct AppShellTurnSteer {
    pub(in crate::app_shell) thread_id: ThreadId,
    pub(in crate::app_shell) turn_id: String,
    pub(in crate::app_shell) client_user_message_id: String,
    pub(in crate::app_shell) items: Vec<UserInput>,
}

/// Run turns, steer or queue prompts, and manage the current goal.
pub(in crate::app_shell) trait TurnBackend {
    fn thread_goal_get(
        &mut self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<ThreadGoalGetResponse>> + Send;

    /// Starts a goal lookup without borrowing the event-loop-owned backend.
    fn thread_goal_get_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<ThreadGoalGetResponse>> + Send + 'static;

    fn thread_goal_set(
        &mut self,
        thread_id: ThreadId,
        objective: Option<String>,
        status: Option<ThreadGoalStatus>,
        token_budget: Option<Option<i64>>,
    ) -> impl Future<Output = Result<ThreadGoalSetResponse>> + Send;

    /// Resumes a goal without borrowing the event-loop-owned backend.
    fn resume_usage_limited_goal_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<ThreadGoalSetResponse>> + Send + 'static;

    fn thread_goal_clear(
        &mut self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<ThreadGoalClearResponse>> + Send;

    fn turn_start(
        &mut self,
        params: AppShellTurnStart,
    ) -> impl Future<Output = Result<TurnStartResponse>> + Send;

    fn turn_start_in_background(
        &self,
        params: AppShellTurnStart,
    ) -> impl Future<Output = Result<TurnStartResponse>> + Send + 'static;

    fn thread_queue_list_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<Vec<QueuedSubmission>>> + Send + 'static;

    fn thread_queue_mutate_in_background(
        &self,
        thread_id: ThreadId,
        rpc: QueueRpc,
    ) -> impl Future<Output = Result<QueueRpcResponse>> + Send + 'static;

    fn thread_compact_start_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<()>> + Send + 'static;

    fn turn_interrupt(
        &mut self,
        thread_id: ThreadId,
        turn_id: String,
    ) -> impl Future<Output = std::result::Result<(), TypedRequestError>> + Send;

    fn turn_steer_in_background(
        &self,
        params: AppShellTurnSteer,
    ) -> impl Future<Output = Result<TurnSteerResponse>> + Send + 'static;

    fn turn_steer(
        &mut self,
        params: AppShellTurnSteer,
    ) -> impl Future<Output = std::result::Result<TurnSteerResponse, TypedRequestError>> + Send;
}

impl TurnBackend for AppServerSession {
    async fn thread_goal_get(&mut self, thread_id: ThreadId) -> Result<ThreadGoalGetResponse> {
        AppServerSession::thread_goal_get(self, thread_id).await
    }

    fn thread_goal_get_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<ThreadGoalGetResponse>> + Send + 'static {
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
    ) -> impl Future<Output = Result<ThreadGoalSetResponse>> + Send + 'static {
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

    async fn turn_start(&mut self, params: AppShellTurnStart) -> Result<TurnStartResponse> {
        crate::app_shell::backend_background::start_turn(self.request_handle(), params).await
    }

    fn turn_start_in_background(
        &self,
        params: AppShellTurnStart,
    ) -> impl Future<Output = Result<TurnStartResponse>> + Send + 'static {
        crate::app_shell::backend_background::start_turn(
            AppServerSession::request_handle(self),
            params,
        )
    }

    fn thread_queue_list_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<Vec<QueuedSubmission>>> + Send + 'static {
        crate::app_shell::backend_background::list_queued_messages(
            AppServerSession::request_handle(self),
            thread_id,
        )
    }

    fn thread_queue_mutate_in_background(
        &self,
        thread_id: ThreadId,
        rpc: QueueRpc,
    ) -> impl Future<Output = Result<QueueRpcResponse>> + Send + 'static {
        crate::app_shell::backend_background::mutate_queue(
            AppServerSession::request_handle(self),
            thread_id,
            rpc,
        )
    }

    fn thread_compact_start_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<()>> + Send + 'static {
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
    ) -> impl Future<Output = Result<TurnSteerResponse>> + Send + 'static {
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
}
