use super::HarnessBackend;
use super::antigravity_side::AntigravitySide;
use super::claude_side::ClaudeSide;
use super::routing::ThreadsByHarness;
use crate::app_server_session::AppServerStartedThread;
use crate::app_server_session::ForkGoalContinuation;
use crate::app_shell::backend::SessionBackend;
use crate::app_shell::backend::ThreadRehydration;
use crate::harness::Harness;
use crate::legacy_core::config::Config;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadListParams;
use codex_app_server_protocol::ThreadListResponse;
use codex_app_server_protocol::ThreadStartSource;
use codex_app_server_protocol::ThreadUsage;
use codex_protocol::ThreadId;
use color_eyre::Result;
use color_eyre::eyre::eyre;
use futures::TryFutureExt;
use futures::future::BoxFuture;
use std::future::Future;
use tokio::task::JoinHandle;

const ANTIGRAVITY_FORKS: &str = "Antigravity conversations cannot be forked from Azel yet";

impl SessionBackend for HarnessBackend {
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
                SessionBackend::start_thread_with_session_start_source(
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
                Harness::Codex => Box::pin(SessionBackend::start_new_thread_in_background(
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
                SessionBackend::resume_thread(&mut self.codex, config, thread_id).await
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
            |codex, config| SessionBackend::resume_thread_in_background(codex, config, thread_id),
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
                SessionBackend::fork_side_thread_in_background(codex, config, thread_id)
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
            Harness::Codex => SessionBackend::fork_thread(&mut self.codex, config, thread_id).await,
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
                SessionBackend::fork_thread_before_turn(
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
                SessionBackend::fork_thread_before_turn_in_background(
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
        previous: std::sync::Arc<crate::app_shell::agent_trace::Trace>,
    ) -> impl Future<Output = Result<crate::app_shell::agent_trace::Trace>> + Send + 'static {
        self.route_thread(
            root,
            |claude, root| {
                let claude = claude.clone();
                async move { claude.agent_trace(root).await }
            },
            // Antigravity reports no subagents over ACP.
            |_, _| std::future::ready(Ok(crate::app_shell::agent_trace::Trace::default())),
            |codex, root| SessionBackend::agent_trace_in_background(codex, root, previous),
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
            SessionBackend::thread_read_full_in_background,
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
            SessionBackend::thread_rehydrate_in_background,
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
            SessionBackend::thread_usage_in_background,
        )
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
            Harness::Codex => SessionBackend::thread_archive(&mut self.codex, thread_id).await,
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
            Harness::Codex => SessionBackend::thread_unarchive(&mut self.codex, thread_id).await,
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
            SessionBackend::thread_delete_in_background,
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
            SessionBackend::thread_descendant_count_in_background,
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
            |codex, name| SessionBackend::thread_set_name_in_background(codex, thread_id, name),
        )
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
            Harness::Codex => SessionBackend::unsubscribe_thread(&mut self.codex, thread_id).await,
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
        SessionBackend::unsubscribe_threads(&self.codex, codex).await;
    }

    fn unsubscribe_threads_in_background(&self, thread_ids: Vec<ThreadId>) -> JoinHandle<()> {
        let ThreadsByHarness {
            codex,
            claude,
            antigravity,
        } = self.owners().group(thread_ids);
        let host = self.claude.host.clone();
        let antigravity_host = self.antigravity.host.clone();
        let codex = SessionBackend::unsubscribe_threads_in_background(&self.codex, codex);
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
