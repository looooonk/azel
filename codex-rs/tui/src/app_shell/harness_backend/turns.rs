use super::HarnessBackend;
use super::antigravity_side::AntigravitySide;
use super::claude_side::ClaudeSide;
use crate::app_shell::backend::AppShellTurnStart;
use crate::app_shell::backend::AppShellTurnSteer;
use crate::app_shell::backend::TurnBackend;
use crate::app_shell::queued_messages::QueueRpc;
use crate::app_shell::queued_messages::QueueRpcResponse;
use crate::harness::Harness;
use codex_app_server_client::TypedRequestError;
use codex_app_server_protocol::QueuedSubmission;
use codex_app_server_protocol::ThreadGoalClearResponse;
use codex_app_server_protocol::ThreadGoalGetResponse;
use codex_app_server_protocol::ThreadGoalSetResponse;
use codex_app_server_protocol::ThreadGoalStatus;
use codex_app_server_protocol::TurnStartResponse;
use codex_app_server_protocol::TurnSteerResponse;
use codex_protocol::ThreadId;
use color_eyre::Result;
use color_eyre::eyre::eyre;
use std::future::Future;

const CLAUDE_GOALS: &str = "Goals are not available in Claude Code sessions";
const ANTIGRAVITY_GOALS: &str = "Goals are not available in Antigravity sessions";

impl TurnBackend for HarnessBackend {
    async fn thread_goal_get(&mut self, thread_id: ThreadId) -> Result<ThreadGoalGetResponse> {
        match self.harness_of(thread_id) {
            Harness::ClaudeCode | Harness::Antigravity => Ok(ThreadGoalGetResponse { goal: None }),
            Harness::Codex => TurnBackend::thread_goal_get(&mut self.codex, thread_id).await,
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
            TurnBackend::thread_goal_get_in_background,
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
                TurnBackend::thread_goal_set(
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
            TurnBackend::resume_usage_limited_goal_in_background,
        )
    }

    async fn thread_goal_clear(&mut self, thread_id: ThreadId) -> Result<ThreadGoalClearResponse> {
        match self.harness_of(thread_id) {
            Harness::ClaudeCode | Harness::Antigravity => {
                Ok(ThreadGoalClearResponse { cleared: false })
            }
            Harness::Codex => TurnBackend::thread_goal_clear(&mut self.codex, thread_id).await,
        }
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
            TurnBackend::turn_start_in_background,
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
            TurnBackend::thread_queue_list_in_background,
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
            |codex, rpc| TurnBackend::thread_queue_mutate_in_background(codex, thread_id, rpc),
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
            TurnBackend::thread_compact_start_in_background,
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
                TurnBackend::turn_interrupt(&mut self.codex, thread_id, turn_id).await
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
            TurnBackend::turn_steer_in_background,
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
            Harness::Codex => TurnBackend::turn_steer(&mut self.codex, params).await,
        }
    }
}

/// A failed bridged harness call, in the shape of a failed app-server request.
fn bridged_request_error(method: &str, error: impl std::fmt::Display) -> TypedRequestError {
    TypedRequestError::Transport {
        method: method.to_string(),
        source: std::io::Error::other(error.to_string()),
    }
}
