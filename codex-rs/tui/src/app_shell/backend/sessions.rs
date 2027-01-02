use super::app_shell_request_id;
use crate::app_server_session::AgentHistoryTask;
use crate::app_server_session::AppServerSession;
use crate::app_server_session::AppServerStartedThread;
use crate::app_server_session::ForkGoalContinuation;
use crate::app_server_session::spawn_resumed_agent_history;
use crate::legacy_core::config::Config;
use codex_app_server_protocol::ClientRequest;
use codex_app_server_protocol::GetAccountTokenUsageParams;
use codex_app_server_protocol::GetAccountTokenUsageResponse;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadListParams;
use codex_app_server_protocol::ThreadListResponse;
use codex_app_server_protocol::ThreadStartSource;
use codex_app_server_protocol::ThreadUsage;
use codex_protocol::ThreadId;
use color_eyre::Result;
use std::future::Future;
use tokio::task::JoinHandle;

#[derive(Debug)]
pub(in crate::app_shell) struct ThreadRehydration {
    pub(in crate::app_shell) thread: Thread,
    pub(in crate::app_shell) timeline: Option<crate::app_server_session::ThreadTimeline>,
    pub(in crate::app_shell) agent_history_task: Option<AgentHistoryTask>,
}

/// Open, list, load and manage stored conversations and their subscriptions.
pub(in crate::app_shell) trait SessionBackend {
    fn start_thread_with_session_start_source(
        &mut self,
        config: &Config,
        session_start_source: Option<ThreadStartSource>,
        model_provider_override: Option<&str>,
        workspace_roots: Option<&[std::path::PathBuf]>,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send;

    fn start_new_thread_in_background(
        &mut self,
        config: &Config,
        provider: Option<&str>,
        workspace_roots: Option<&[std::path::PathBuf]>,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + 'static;

    fn resume_thread(
        &mut self,
        config: Config,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send;

    fn resume_thread_in_background(
        &self,
        config: Config,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + 'static;

    fn fork_side_thread_in_background(
        &self,
        config: Config,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + 'static;

    fn fork_thread(
        &mut self,
        config: Config,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send;

    fn fork_thread_before_turn(
        &mut self,
        config: Config,
        thread_id: ThreadId,
        before_turn_id: String,
        goal_continuation: ForkGoalContinuation,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send;

    fn fork_thread_before_turn_in_background(
        &self,
        config: Config,
        thread_id: ThreadId,
        before_turn_id: String,
        goal_continuation: ForkGoalContinuation,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + 'static;

    fn thread_list(
        &mut self,
        params: ThreadListParams,
    ) -> impl Future<Output = Result<ThreadListResponse>> + Send;

    /// Starts a session-list lookup without borrowing the event-loop-owned backend.
    fn thread_list_in_background(
        &self,
        params: ThreadListParams,
    ) -> impl Future<Output = Result<ThreadListResponse>> + Send + 'static;

    fn agent_trace_in_background(
        &self,
        root: ThreadId,
        previous: std::sync::Arc<crate::app_shell::agent_trace::Trace>,
    ) -> impl Future<Output = Result<crate::app_shell::agent_trace::Trace>> + Send + 'static;

    /// Reads a complete thread transcript without borrowing the event-loop-owned backend.
    fn thread_read_full_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<Thread>> + Send + 'static;

    /// Reads metadata and a complete paginated transcript for shell rehydration.
    fn thread_rehydrate_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<ThreadRehydration>> + Send + 'static;

    /// Starts a current-thread usage lookup without borrowing the event-loop-owned backend.
    fn thread_usage_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<Option<ThreadUsage>>> + Send + 'static;

    fn thread_archive(&mut self, thread_id: ThreadId) -> impl Future<Output = Result<()>> + Send;

    fn thread_unarchive(
        &mut self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<Thread>> + Send;

    fn thread_delete(&mut self, thread_id: ThreadId) -> impl Future<Output = Result<()>> + Send;

    fn thread_delete_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<()>> + Send + 'static;

    fn thread_descendant_count_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<usize>> + Send + 'static;

    fn thread_set_name(
        &mut self,
        thread_id: ThreadId,
        name: String,
    ) -> impl Future<Output = Result<()>> + Send;

    fn thread_set_name_in_background(
        &self,
        thread_id: ThreadId,
        name: String,
    ) -> impl Future<Output = Result<()>> + Send + 'static;

    fn unsubscribe_thread(
        &mut self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<()>> + Send;

    fn unsubscribe_threads(&self, thread_ids: Vec<ThreadId>) -> impl Future<Output = ()> + Send;

    /// Starts best-effort subscription cleanup without blocking the shell event loop.
    fn unsubscribe_threads_in_background(&self, thread_ids: Vec<ThreadId>) -> JoinHandle<()>;
}

impl SessionBackend for AppServerSession {
    async fn start_thread_with_session_start_source(
        &mut self,
        config: &Config,
        session_start_source: Option<ThreadStartSource>,
        model_provider_override: Option<&str>,
        workspace_roots: Option<&[std::path::PathBuf]>,
    ) -> Result<AppServerStartedThread> {
        AppServerSession::start_thread_with_session_start_source(
            self,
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
        self.start_prepared_thread(
            config,
            config.clone(),
            Some(ThreadStartSource::Clear),
            provider,
            workspace_roots,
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
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + 'static {
        AppServerSession::resume_thread_in_background(self, config, thread_id)
    }

    fn fork_side_thread_in_background(
        &self,
        config: Config,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + 'static {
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
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + 'static {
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
    ) -> impl Future<Output = Result<ThreadListResponse>> + Send + 'static {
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
    ) -> impl Future<Output = Result<crate::app_shell::agent_trace::Trace>> + Send + 'static {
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
    ) -> impl Future<Output = Result<Thread>> + Send + 'static {
        let request_handle = AppServerSession::request_handle(self);
        crate::app_server_session::read_thread_history(request_handle, thread_id)
    }

    fn thread_rehydrate_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<ThreadRehydration>> + Send + 'static {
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

    fn thread_usage_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<Option<ThreadUsage>>> + Send + 'static {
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
    ) -> impl Future<Output = Result<()>> + Send + 'static {
        crate::app_shell::backend_background::delete_thread(
            AppServerSession::request_handle(self),
            thread_id,
        )
    }

    fn thread_descendant_count_in_background(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<usize>> + Send + 'static {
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
    ) -> impl Future<Output = Result<()>> + Send + 'static {
        crate::app_shell::backend_background::set_thread_name(
            AppServerSession::request_handle(self),
            thread_id,
            name,
        )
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
}
