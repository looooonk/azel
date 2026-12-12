//! Turning thread start, resume, and fork responses into session state.

use super::AppServerStartedThread;
use super::ThreadParamsMode;
use crate::legacy_core::config::Config;
use crate::session_state::MessageHistoryMetadata;
use crate::session_state::ThreadSessionState;
use codex_app_server_protocol::AskForApproval;
use codex_app_server_protocol::GetAccountRateLimitsResponse;
use codex_app_server_protocol::RateLimitSnapshot;
use codex_app_server_protocol::ThreadForkResponse;
use codex_app_server_protocol::ThreadResumeResponse;
use codex_app_server_protocol::ThreadStartResponse;
use codex_protocol::ThreadId;
use codex_protocol::models::ActivePermissionProfile;
use codex_protocol::models::PermissionProfile;
use codex_utils_path_uri::LegacyAppPathString;
use codex_utils_path_uri::PathUri;
use color_eyre::eyre::Result;
use std::path::PathBuf;

pub(super) async fn started_thread_from_start_response(
    response: ThreadStartResponse,
    config: &Config,
    thread_params_mode: ThreadParamsMode,
) -> Result<AppServerStartedThread> {
    let session =
        thread_session_state_from_thread_start_response(&response, config, thread_params_mode)
            .await
            .map_err(color_eyre::eyre::Report::msg)?;
    Ok(AppServerStartedThread {
        session,
        thread_status: response.thread.status,
        turns: response.thread.turns,
        timeline: None,
        agent_threads: Vec::new(),
        agent_history_task: None,
    })
}

pub(super) async fn started_thread_from_resume_response(
    response: ThreadResumeResponse,
    config: &Config,
    thread_params_mode: ThreadParamsMode,
) -> Result<AppServerStartedThread> {
    let session =
        thread_session_state_from_thread_resume_response(&response, config, thread_params_mode)
            .await
            .map_err(color_eyre::eyre::Report::msg)?;
    Ok(AppServerStartedThread {
        session,
        thread_status: response.thread.status,
        turns: response.thread.turns,
        timeline: None,
        agent_threads: Vec::new(),
        agent_history_task: None,
    })
}

pub(super) async fn started_thread_from_fork_response(
    response: ThreadForkResponse,
    config: &Config,
    thread_params_mode: ThreadParamsMode,
) -> Result<AppServerStartedThread> {
    let session =
        thread_session_state_from_thread_fork_response(&response, config, thread_params_mode)
            .await
            .map_err(color_eyre::eyre::Report::msg)?;
    Ok(AppServerStartedThread {
        session,
        thread_status: response.thread.status,
        turns: response.thread.turns,
        timeline: None,
        agent_threads: Vec::new(),
        agent_history_task: None,
    })
}

pub(super) async fn thread_session_state_from_thread_start_response(
    response: &ThreadStartResponse,
    config: &Config,
    thread_params_mode: ThreadParamsMode,
) -> Result<ThreadSessionState, String> {
    let permission_profile = display_permission_profile_from_thread_response(
        &response.sandbox,
        &response.cwd,
        config,
        thread_params_mode,
    )?;
    thread_session_state_from_thread_response(
        &response.thread.id,
        response.thread.forked_from_id.clone(),
        response.thread.name.clone(),
        response.thread.path.clone(),
        response.model.clone(),
        response.model_provider.clone(),
        response.service_tier.clone(),
        response.approval_policy,
        response.approvals_reviewer.to_core(),
        permission_profile,
        response.active_permission_profile.clone().map(Into::into),
        response.cwd.clone(),
        response.runtime_workspace_roots.clone(),
        response.instruction_source_path_uris(),
        response.reasoning_effort.clone(),
        config,
    )
    .await
    .map(|mut session| {
        session.new_for_title = response.thread.forked_from_id.is_none()
            && response.thread.parent_thread_id.is_none()
            && response.thread.name.is_none()
            && response.thread.preview.is_empty()
            && response.thread.turns.is_empty();
        session.ephemeral = response.thread.ephemeral;
        session.can_accept_direct_input = response.thread.can_accept_direct_input != Some(false);
        session.daybreak_enabled = response
            .thread
            .daybreak_enabled
            .unwrap_or(response.thread.ephemeral && config.daybreak_enabled);
        session
    })
}

pub(super) async fn thread_session_state_from_thread_resume_response(
    response: &ThreadResumeResponse,
    config: &Config,
    thread_params_mode: ThreadParamsMode,
) -> Result<ThreadSessionState, String> {
    let permission_profile = if matches!(thread_params_mode, ThreadParamsMode::Embedded)
        && response.active_permission_profile.is_none()
    {
        response
            .sandbox
            .permission_profile_for_cwd(
                &PathUri::try_from(response.cwd.clone()).map_err(|e| e.to_string())?,
            )
            .map_err(|e| e.to_string())?
    } else {
        display_permission_profile_from_thread_response(
            &response.sandbox,
            &response.cwd,
            config,
            thread_params_mode,
        )?
    };
    thread_session_state_from_thread_response(
        &response.thread.id,
        response.thread.forked_from_id.clone(),
        response.thread.name.clone(),
        response.thread.path.clone(),
        response.model.clone(),
        response.model_provider.clone(),
        response.service_tier.clone(),
        response.approval_policy,
        response.approvals_reviewer.to_core(),
        permission_profile,
        response.active_permission_profile.clone().map(Into::into),
        response.cwd.clone(),
        response.runtime_workspace_roots.clone(),
        response.instruction_source_path_uris(),
        response.reasoning_effort.clone(),
        config,
    )
    .await
    .map(|mut session| {
        session.ephemeral = response.thread.ephemeral;
        session.can_accept_direct_input = response.thread.can_accept_direct_input != Some(false);
        session.daybreak_enabled = response.thread.daybreak_enabled.unwrap_or(false);
        session
    })
}

pub(super) async fn thread_session_state_from_thread_fork_response(
    response: &ThreadForkResponse,
    config: &Config,
    thread_params_mode: ThreadParamsMode,
) -> Result<ThreadSessionState, String> {
    let permission_profile = display_permission_profile_from_thread_response(
        &response.sandbox,
        &response.cwd,
        config,
        thread_params_mode,
    )?;
    thread_session_state_from_thread_response(
        &response.thread.id,
        response.thread.forked_from_id.clone(),
        response.thread.name.clone(),
        response.thread.path.clone(),
        response.model.clone(),
        response.model_provider.clone(),
        response.service_tier.clone(),
        response.approval_policy,
        response.approvals_reviewer.to_core(),
        permission_profile,
        response.active_permission_profile.clone().map(Into::into),
        response.cwd.clone(),
        response.runtime_workspace_roots.clone(),
        response.instruction_source_path_uris(),
        response.reasoning_effort.clone(),
        config,
    )
    .await
    .map(|mut session| {
        session.ephemeral = response.thread.ephemeral;
        session.can_accept_direct_input = response.thread.can_accept_direct_input != Some(false);
        session.daybreak_enabled = response.thread.daybreak_enabled.unwrap_or(false);
        session
    })
}

pub(super) fn display_permission_profile_from_thread_response(
    sandbox: &codex_app_server_protocol::SandboxPolicy,
    cwd: &LegacyAppPathString,
    config: &Config,
    thread_params_mode: ThreadParamsMode,
) -> Result<PermissionProfile, String> {
    match thread_params_mode {
        ThreadParamsMode::Embedded => Ok(config.permissions.effective_permission_profile()),
        ThreadParamsMode::Remote | ThreadParamsMode::Cloud => sandbox
            .permission_profile_for_cwd(&PathUri::try_from(cwd.clone()).map_err(|e| e.to_string())?)
            .map_err(|e| e.to_string()),
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "session mapping keeps explicit fields"
)]
pub(crate) async fn thread_session_state_from_thread_response(
    thread_id: &str,
    forked_from_id: Option<String>,
    thread_name: Option<String>,
    rollout_path: Option<PathBuf>,
    model: String,
    model_provider_id: String,
    service_tier: Option<String>,
    approval_policy: AskForApproval,
    approvals_reviewer: codex_protocol::config_types::ApprovalsReviewer,
    permission_profile: PermissionProfile,
    active_permission_profile: Option<ActivePermissionProfile>,
    cwd: LegacyAppPathString,
    runtime_workspace_roots: Vec<LegacyAppPathString>,
    instruction_source_paths: Vec<PathUri>,
    reasoning_effort: Option<codex_protocol::openai_models::ReasoningEffort>,
    config: &Config,
) -> Result<ThreadSessionState, String> {
    let thread_id = ThreadId::from_string(thread_id)
        .map_err(|err| format!("thread id `{thread_id}` is invalid: {err}"))?;
    let forked_from_id = forked_from_id
        .as_deref()
        .map(ThreadId::from_string)
        .transpose()
        .map_err(|err| format!("forked_from_id is invalid: {err}"))?;
    let history_config =
        codex_message_history::HistoryConfig::new(config.codex_home.clone(), &config.history);
    let (log_id, entry_count) = codex_message_history::history_metadata(&history_config).await;
    Ok(ThreadSessionState {
        new_for_title: false,
        ephemeral: config.ephemeral,
        can_accept_direct_input: true,
        daybreak_enabled: config.daybreak_enabled,
        thread_id,
        forked_from_id,
        fork_parent_title: None,
        thread_name,
        model,
        model_provider_id,
        service_tier,
        approval_policy,
        approvals_reviewer,
        permission_profile,
        active_permission_profile,
        cwd,
        runtime_workspace_roots,
        instruction_source_paths,
        reasoning_effort,
        collaboration_mode: None,
        personality: config.personality,
        message_history: Some(MessageHistoryMetadata {
            log_id,
            entry_count,
        }),
        network_proxy: None,
        rollout_path,
        bridged: None,
    })
}

pub(crate) fn app_server_rate_limit_snapshots(
    response: GetAccountRateLimitsResponse,
) -> Vec<RateLimitSnapshot> {
    let primary_limit_id = response.rate_limits.limit_id.clone();
    let mut snapshots = vec![response.rate_limits];
    if let Some(by_limit_id) = response.rate_limits_by_limit_id {
        snapshots.extend(by_limit_id.into_iter().filter_map(|(limit_id, snapshot)| {
            if primary_limit_id.as_deref().is_some_and(|primary_limit_id| {
                primary_limit_id == limit_id
                    || Some(primary_limit_id) == snapshot.limit_id.as_deref()
            }) {
                None
            } else {
                Some(snapshot)
            }
        }));
    }
    snapshots
}
