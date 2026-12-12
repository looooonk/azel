//! The Claude Code half of the harness router: turns bridge results into the
//! shapes the shell already consumes for Codex sessions.

use super::super::backend::AppShellTurnStart;
use super::super::backend::AppShellTurnSteer;
use super::super::queued_messages::QueueRpc;
use super::super::queued_messages::QueueRpcResponse;
use crate::app_server_session::AppServerStartedThread;
use crate::app_server_session::thread_session_state_from_thread_response;
use crate::harness::BridgedSession;
use crate::harness::CLAUDE_DEFAULT_MODEL;
use crate::harness::CLAUDE_FAST_TIER;
use crate::harness::HarnessPermissionMode;
use crate::harness::claude_effort;
use crate::harness::claude_effort_level;
use crate::legacy_core::config::Config;
use azel_claude_bridge::CLAUDE_PROVIDER_ID;
use azel_claude_bridge::ClaudeHost;
use azel_claude_bridge::ClaudeThread;
use azel_claude_bridge::QueueOutcome;
use azel_claude_bridge::ThreadSettings;
use codex_app_server_protocol::AskForApproval;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadSettingsUpdateParams;
use codex_app_server_protocol::TurnStartResponse;
use codex_app_server_protocol::TurnSteerResponse;
use codex_protocol::ThreadId;
use codex_utils_absolute_path::AbsolutePathBuf;
use codex_utils_path_uri::PathUri;
use color_eyre::Result;
use color_eyre::eyre::eyre;
use std::collections::HashMap;
use std::sync::Arc;
use std::sync::Mutex;

/// Claude Code sessions as the router sees them.
#[derive(Clone)]
pub(in crate::app_shell) struct ClaudeSide {
    pub(in crate::app_shell) host: ClaudeHost,
    fallback_cwd: AbsolutePathBuf,
    /// Whether each thread ID seen so far is a Claude Code session.
    owners: Arc<Mutex<HashMap<String, bool>>>,
}

impl ClaudeSide {
    pub(in crate::app_shell) fn new(host: ClaudeHost, fallback_cwd: AbsolutePathBuf) -> Self {
        Self {
            host,
            fallback_cwd,
            owners: Arc::default(),
        }
    }

    /// Whether a thread is a Claude Code session.
    ///
    /// A caller can choose a Claude session's UUID, including a UUIDv7.
    /// A positive store lookup or explicit listing takes precedence over its shape.
    pub(in crate::app_shell) fn owns(&self, thread_id: ThreadId) -> bool {
        let id = thread_id.to_string();
        if let Some(owned) = lock(&self.owners).get(&id) {
            return *owned;
        }
        // Known Claude sessions are registered on listing/start. Keep the common
        // unlisted Codex notification path off the filesystem.
        if id.as_bytes().get(14) == Some(&b'7') {
            return false;
        }
        let owned = self.host.owns(&id);
        lock(&self.owners).insert(id, owned);
        owned
    }

    pub(in crate::app_shell) fn remember(&self, thread_id: &str) {
        lock(&self.owners).insert(thread_id.to_string(), true);
    }

    pub(in crate::app_shell) fn fallback_cwd(&self) -> AbsolutePathBuf {
        self.fallback_cwd.clone()
    }

    /// Starts a new Claude Code session with the user's last choices.
    pub(in crate::app_shell) fn start(
        &self,
        config: &Config,
        workspace_roots: Option<&[std::path::PathBuf]>,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + use<> {
        let side = self.clone();
        let config = config.clone();
        let roots = workspace_roots.map(<[_]>::to_vec);
        async move {
            let roots = match roots {
                Some(paths) => paths
                    .into_iter()
                    .map(AbsolutePathBuf::try_from)
                    .collect::<std::result::Result<Vec<_>, _>>()?,
                None => config.workspace_roots.clone(),
            };
            let workspace =
                azel_claude_bridge::Workspace::new(config.cwd.clone()).with_additional_dirs(roots);
            let settings = side.host.default_settings();
            let opened = side.host.start_thread(workspace, settings.clone()).await?;
            side.remember(&opened.thread.id);
            let mut started = started_thread(config, opened, settings, &side.host).await?;
            started.session.new_for_title = true;
            Ok(started)
        }
    }

    pub(in crate::app_shell) fn resume(
        &self,
        config: Config,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + use<> {
        let side = self.clone();
        async move {
            let id = thread_id.to_string();
            let opened = side
                .host
                .resume_thread(&id, side.host.default_settings(), side.fallback_cwd.clone())
                .await?;
            let settings = side.host.thread_settings(&id).unwrap_or_default();
            started_thread(config, opened, settings, &side.host).await
        }
    }

    pub(in crate::app_shell) fn fork(
        &self,
        config: Config,
        thread_id: ThreadId,
        ephemeral: bool,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + use<> {
        let side = self.clone();
        async move {
            let id = thread_id.to_string();
            let settings = side
                .host
                .thread_settings(&id)
                .unwrap_or_else(|| side.host.default_settings());
            let cwd = side.fallback_cwd.clone();
            let opened = if ephemeral {
                side.host
                    .fork_side_thread(&id, settings.clone(), cwd)
                    .await?
            } else {
                side.host.fork_thread(&id, settings.clone(), cwd).await?
            };
            side.remember(&opened.thread.id);
            started_thread(config, opened, settings, &side.host).await
        }
    }

    /// Copies a session up to, but not including, one of its turns.
    pub(in crate::app_shell) fn fork_before(
        &self,
        config: Config,
        thread_id: ThreadId,
        before_turn_id: String,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + use<> {
        let side = self.clone();
        async move {
            let id = thread_id.to_string();
            let settings = side
                .host
                .thread_settings(&id)
                .unwrap_or_else(|| side.host.default_settings());
            let opened = side
                .host
                .fork_thread_before(
                    &id,
                    Some(&before_turn_id),
                    settings.clone(),
                    side.fallback_cwd.clone(),
                )
                .await?;
            side.remember(&opened.thread.id);
            started_thread(config, opened, settings, &side.host).await
        }
    }

    /// The agent communications view of a session and its subagents.
    pub(in crate::app_shell) async fn agent_trace(
        &self,
        root: ThreadId,
    ) -> Result<super::super::agent_trace::Trace> {
        let id = root.to_string();
        let opened = self.host.read_thread(&id, self.fallback_cwd()).await?;
        let mut thread = opened.thread;
        thread.turns = opened.turns;
        let subagents: Vec<Thread> = self
            .host
            .subagent_threads(&id)
            .await
            .into_iter()
            .map(|subagent| {
                self.remember(&subagent.thread.id);
                let mut thread = subagent.thread;
                thread.turns = subagent.turns;
                thread
            })
            .collect();
        Ok(super::super::agent_trace::claude_trace(&thread, &subagents))
    }

    /// Reads a session with its full history.
    pub(in crate::app_shell) fn read(
        &self,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<Thread>> + Send + use<> {
        let side = self.clone();
        async move {
            let opened = side
                .host
                .read_thread(&thread_id.to_string(), side.fallback_cwd.clone())
                .await?;
            let mut thread = opened.thread;
            thread.turns = opened.turns;
            Ok(thread)
        }
    }

    pub(in crate::app_shell) fn turn_start(
        &self,
        params: AppShellTurnStart,
    ) -> impl Future<Output = Result<TurnStartResponse>> + Send + use<> {
        let host = self.host.clone();
        async move {
            let settings = ThreadSettings {
                model: Some(params.model),
                effort: params
                    .effort
                    .as_ref()
                    .and_then(claude_effort_level)
                    .map(str::to_string),
                permission_mode: None,
                fast_mode: params
                    .service_tier
                    .map(|tier| tier.as_deref() == Some(CLAUDE_FAST_TIER)),
            };
            let turn = host
                .start_turn(
                    &params.thread_id.to_string(),
                    params.items,
                    params.client_user_message_id,
                    settings,
                )
                .await?;
            Ok(TurnStartResponse { turn })
        }
    }

    pub(in crate::app_shell) fn turn_steer(
        &self,
        params: AppShellTurnSteer,
    ) -> impl Future<Output = Result<TurnSteerResponse>> + Send + use<> {
        let host = self.host.clone();
        async move {
            let turn_id = host
                .steer(
                    &params.thread_id.to_string(),
                    params.items,
                    params.client_user_message_id,
                )
                .await?;
            Ok(TurnSteerResponse { turn_id })
        }
    }

    pub(in crate::app_shell) fn queue(
        &self,
        thread_id: ThreadId,
        rpc: QueueRpc,
    ) -> impl Future<Output = Result<QueueRpcResponse>> + Send + use<> {
        let host = self.host.clone();
        async move {
            let id = thread_id.to_string();
            Ok(match rpc {
                QueueRpc::Add {
                    input,
                    client_user_message_id,
                } => match host.queue_add(&id, input, client_user_message_id).await? {
                    QueueOutcome::Queued(submission) => QueueRpcResponse::Added(submission),
                    QueueOutcome::Started(turn) => QueueRpcResponse::Started(*turn),
                },
                QueueRpc::Update {
                    queued_submission_id,
                    input,
                } => QueueRpcResponse::Updated(host.queue_update(
                    &id,
                    &queued_submission_id,
                    input,
                )?),
                QueueRpc::Delete {
                    queued_submission_id,
                } => QueueRpcResponse::Deleted(host.queue_delete(&id, &queued_submission_id)?),
                QueueRpc::Reorder {
                    queued_submission_ids,
                } => {
                    host.queue_reorder(&id, &queued_submission_ids)?;
                    QueueRpcResponse::Reordered
                }
                QueueRpc::Start => QueueRpcResponse::Started(host.queue_start(&id).await?),
            })
        }
    }

    /// Applies a settings change the shell made to a Claude Code session.
    pub(in crate::app_shell) fn update_settings(
        &self,
        update: ThreadSettingsUpdateParams,
    ) -> impl Future<Output = Result<()>> + Send + use<> {
        let host = self.host.clone();
        async move {
            let settings = ThreadSettings {
                model: update.model,
                effort: update
                    .effort
                    .as_ref()
                    .and_then(claude_effort_level)
                    .map(str::to_string),
                permission_mode: update
                    .permissions
                    .as_deref()
                    .and_then(HarnessPermissionMode::from_id)
                    .map(HarnessPermissionMode::to_claude),
                fast_mode: update
                    .service_tier
                    .map(|tier| tier.as_deref() == Some(CLAUDE_FAST_TIER)),
            };
            host.update_settings(&update.thread_id, settings).await?;
            Ok(())
        }
    }
}

/// Builds the shell's session state for a Claude Code session.
async fn started_thread(
    config: Config,
    opened: ClaudeThread,
    settings: ThreadSettings,
    host: &ClaudeHost,
) -> Result<AppServerStartedThread> {
    let ClaudeThread { thread, turns } = opened;
    let settings = host.thread_settings(&thread.id).unwrap_or(settings);
    // The picker lists the model Claude Code's default selects, not the default.
    let model = settings
        .model
        .clone()
        .unwrap_or_else(|| host.catalog_value(CLAUDE_DEFAULT_MODEL));
    let effort = settings.effort.as_deref().and_then(claude_effort);
    let service_tier = (settings.fast_mode == Some(true)).then(|| CLAUDE_FAST_TIER.to_string());
    let permission_mode = settings.permission_mode.as_ref().map_or(
        HarnessPermissionMode::Ask,
        HarnessPermissionMode::from_claude,
    );
    let instructions = instruction_files(
        azel_claude_bridge::ClaudeHome::locate(),
        &AbsolutePathBuf::try_from(thread.cwd.clone())?,
    );
    let mut session = thread_session_state_from_thread_response(
        &thread.id,
        thread.forked_from_id.clone(),
        thread.name.clone(),
        thread.path.clone(),
        model,
        CLAUDE_PROVIDER_ID.to_string(),
        service_tier,
        AskForApproval::OnRequest,
        codex_protocol::config_types::ApprovalsReviewer::User,
        config.permissions.permission_profile().clone(),
        /*active_permission_profile*/ None,
        thread.cwd.clone(),
        std::iter::once(thread.cwd.clone())
            .chain(host.additional_dirs(&thread.id).into_iter().map(Into::into))
            .collect(),
        instructions,
        effort,
        &config,
    )
    .await
    .map_err(|error| eyre!(error))?;
    session.bridged = Some(BridgedSession { permission_mode });
    Ok(AppServerStartedThread {
        session,
        thread_status: thread.status,
        turns,
        timeline: None,
        agent_threads: Vec::new(),
        agent_history_task: None,
    })
}

/// The `CLAUDE.md` files Claude Code loads for a working directory.
fn instruction_files(
    home: Option<azel_claude_bridge::ClaudeHome>,
    cwd: &AbsolutePathBuf,
) -> Vec<PathUri> {
    let user = home.map(|home| home.root().join("CLAUDE.md"));
    let project = [cwd.join("CLAUDE.md"), cwd.join(".claude").join("CLAUDE.md")];
    user.into_iter()
        .chain(project.into_iter().map(AbsolutePathBuf::into_path_buf))
        .filter(|path| path.is_file())
        .filter_map(|path| AbsolutePathBuf::try_from(path).ok())
        .map(PathUri::from)
        .collect()
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

#[cfg(test)]
mod tests {
    use super::*;
    use pretty_assertions::assert_eq;

    #[test]
    fn lists_instructions_from_the_selected_claude_home_and_project() {
        let dir = tempfile::tempdir().unwrap();
        let custom = dir.path().join("custom-config");
        let project = dir.path().join("project");
        std::fs::create_dir(&custom).unwrap();
        std::fs::create_dir(&project).unwrap();
        let files = [custom.join("CLAUDE.md"), project.join("CLAUDE.md")];
        for path in &files {
            std::fs::write(path, "Use the project settings").unwrap();
        }
        let cwd = AbsolutePathBuf::try_from(project).unwrap();
        let result = instruction_files(Some(azel_claude_bridge::ClaudeHome::at(custom)), &cwd);
        assert_eq!(
            result,
            files.map(|path| PathUri::from(AbsolutePathBuf::try_from(path).unwrap()))
        );
    }
}
