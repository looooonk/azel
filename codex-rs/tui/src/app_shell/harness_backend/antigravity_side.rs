//! The Antigravity third of the harness router: turns bridge results into the
//! shapes the shell already consumes for Codex sessions.

use super::super::backend::AppShellTurnStart;
use super::super::backend::AppShellTurnSteer;
use super::super::queued_messages::QueueRpc;
use super::super::queued_messages::QueueRpcResponse;
use crate::app_server_session::AppServerStartedThread;
use crate::app_server_session::thread_session_state_from_thread_response;
use crate::harness::ANTIGRAVITY_DEFAULT_MODEL;
use crate::harness::BridgedSession;
use crate::harness::HarnessPermissionMode;
use crate::harness::antigravity_effort;
use crate::harness::antigravity_level;
use crate::legacy_core::config::Config;
use azel_antigravity_bridge::ANTIGRAVITY_PROVIDER_ID;
use azel_antigravity_bridge::AntigravityHost;
use azel_antigravity_bridge::AntigravitySettings;
use azel_antigravity_bridge::AntigravityThread;
use azel_antigravity_bridge::QueueOutcome;
use codex_app_server_protocol::AskForApproval;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadSettingsUpdateParams;
use codex_app_server_protocol::TurnStartResponse;
use codex_app_server_protocol::TurnSteerResponse;
use codex_protocol::ThreadId;
use codex_utils_absolute_path::AbsolutePathBuf;
use color_eyre::Result;
use color_eyre::eyre::eyre;
use std::collections::HashMap;
use std::sync::Arc;
use std::sync::Mutex;

/// Antigravity conversations as the router sees them.
#[derive(Clone)]
pub(in crate::app_shell) struct AntigravitySide {
    pub(in crate::app_shell) host: AntigravityHost,
    fallback_cwd: AbsolutePathBuf,
    /// Whether each thread ID seen so far is an Antigravity conversation.
    owners: Arc<Mutex<HashMap<String, bool>>>,
}

impl AntigravitySide {
    pub(in crate::app_shell) fn new(host: AntigravityHost, fallback_cwd: AbsolutePathBuf) -> Self {
        Self {
            host,
            fallback_cwd,
            owners: Arc::default(),
        }
    }

    /// Whether a thread is an Antigravity conversation.
    pub(in crate::app_shell) fn owns(&self, thread_id: ThreadId) -> bool {
        let id = thread_id.to_string();
        if let Some(owned) = lock(&self.owners).get(&id) {
            return *owned;
        }
        // Codex threads have UUIDv7 IDs; keep their notifications off the store.
        if id.as_bytes().get(14) == Some(&b'7') {
            return false;
        }
        let owned = self.host.owns(&id);
        // Only a positive answer is final: a listing can still introduce it.
        if owned {
            lock(&self.owners).insert(id, owned);
        }
        owned
    }

    pub(in crate::app_shell) fn remember(&self, thread_id: &str) {
        lock(&self.owners).insert(thread_id.to_string(), true);
    }

    pub(in crate::app_shell) fn fallback_cwd(&self) -> AbsolutePathBuf {
        self.fallback_cwd.clone()
    }

    /// Starts a conversation with the user's last choices.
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
                Some(paths) => paths,
                None => config
                    .workspace_roots
                    .iter()
                    .map(codex_utils_absolute_path::AbsolutePathBuf::to_path_buf)
                    .collect(),
            };
            let roots = roots
                .into_iter()
                .filter(|root| root.as_path() != config.cwd.as_path())
                .collect();
            let opened = side
                .host
                .start_thread(config.cwd.clone(), roots, AntigravitySettings::default())
                .await?;
            side.remember(&opened.thread.id);
            started_thread(config, opened, &side.host).await
        }
    }

    pub(in crate::app_shell) fn resume(
        &self,
        config: Config,
        thread_id: ThreadId,
    ) -> impl Future<Output = Result<AppServerStartedThread>> + Send + use<> {
        let side = self.clone();
        async move {
            let opened = side
                .host
                .resume_thread(&thread_id.to_string(), side.fallback_cwd.clone())
                .await?;
            side.remember(&opened.thread.id);
            started_thread(config, opened, &side.host).await
        }
    }

    /// Reads a conversation with its full history.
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
            let settings = AntigravitySettings {
                model: Some(params.model).filter(|model| model != ANTIGRAVITY_DEFAULT_MODEL),
                thought_level: params
                    .effort
                    .as_ref()
                    .and_then(antigravity_level)
                    .map(str::to_string),
                mode: None,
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
            let turn_id = host.steer(
                &params.thread_id.to_string(),
                params.items,
                params.client_user_message_id,
            )?;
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

    /// Applies a settings change the shell made to a conversation.
    pub(in crate::app_shell) fn update_settings(
        &self,
        update: ThreadSettingsUpdateParams,
    ) -> impl Future<Output = Result<()>> + Send + use<> {
        let host = self.host.clone();
        async move {
            let mode = match update.permissions.as_deref() {
                None => None,
                Some(id) => Some(
                    HarnessPermissionMode::from_id(id)
                        .and_then(HarnessPermissionMode::antigravity_id)
                        .ok_or_else(|| eyre!("Antigravity has no {id} permission mode"))?,
                ),
            };
            let settings = AntigravitySettings {
                model: update.model,
                thought_level: update
                    .effort
                    .as_ref()
                    .and_then(antigravity_level)
                    .map(str::to_string),
                mode: mode.map(str::to_string),
            };
            host.update_settings(&update.thread_id, settings).await?;
            Ok(())
        }
    }
}

/// Builds the shell's session state for an Antigravity conversation, with
/// the settings Antigravity accepted.
async fn started_thread(
    config: Config,
    opened: AntigravityThread,
    host: &AntigravityHost,
) -> Result<AppServerStartedThread> {
    let AntigravityThread { thread, turns } = opened;
    let settings = host.thread_settings(&thread.id).unwrap_or_default();
    let model = settings
        .model
        .clone()
        .unwrap_or_else(|| ANTIGRAVITY_DEFAULT_MODEL.to_string());
    let effort = settings
        .thought_level
        .as_deref()
        .and_then(antigravity_effort);
    let permission_mode = settings
        .mode
        .as_deref()
        .and_then(HarnessPermissionMode::from_antigravity)
        .unwrap_or(HarnessPermissionMode::Ask);
    let mut session = thread_session_state_from_thread_response(
        &thread.id,
        thread.forked_from_id.clone(),
        thread.name.clone(),
        thread.path.clone(),
        model,
        ANTIGRAVITY_PROVIDER_ID.to_string(),
        /*service_tier*/ None,
        AskForApproval::OnRequest,
        codex_protocol::config_types::ApprovalsReviewer::User,
        config.permissions.permission_profile().clone(),
        /*active_permission_profile*/ None,
        thread.cwd.clone(),
        std::iter::once(thread.cwd.clone())
            .chain(host.additional_dirs(&thread.id).into_iter().map(Into::into))
            .collect(),
        /*instruction_source_paths*/ Vec::new(),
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

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}
