//! App-server session facade used by the TUI event loop.
//!
//! This module owns the typed JSON-RPC calls needed by the TUI and keeps
//! request/response plumbing out of `App` and `ChatWidget`.

mod agent_history;
mod background;
mod history;
mod side;
pub(crate) use history::HistoryReader;
pub(crate) use history::read_thread_history;
mod managed_worktree;
mod models;
pub(crate) use models::load_models;
pub(crate) use models::read_model_requirements;
mod new_thread_defaults;
mod resume_settings;
use resume_settings::ResumeModelSettings;
mod resume_permissions;
use resume_permissions::ResumePermissions;
#[cfg(test)]
#[path = "app_server_session/lifecycle_tests.rs"]
mod lifecycle_tests;
mod provider_selection;
mod timeline;
mod web_search;
pub(crate) mod writer_handoff;

pub(crate) use agent_history::AgentHistorySnapshot;
pub(crate) use agent_history::AgentHistoryTask;
pub(crate) use agent_history::AgentHistoryUpdate;
pub(crate) use agent_history::spawn_resumed_agent_history;
pub(crate) use managed_worktree::check_worktree_source;
pub(crate) use managed_worktree::start_managed_worktree_thread;
pub(crate) use timeline::ThreadTimeline;
pub(crate) use timeline::load_thread_timeline;

use crate::legacy_core::config::Config;
use crate::legacy_core::config::ConfigOverrides;
use crate::service_tier_resolution;
use crate::session_state::ThreadSessionState;
use codex_app_server_client::AppServerClient;
use codex_app_server_client::AppServerEvent;
use codex_app_server_client::AppServerPath;
use codex_app_server_client::AppServerRequestHandle;
use codex_app_server_client::TypedRequestError;
use codex_app_server_protocol::AskForApproval;
use codex_app_server_protocol::ClientRequest;
use codex_app_server_protocol::GetAccountRateLimitsResponse;
use codex_app_server_protocol::JSONRPCErrorError;
use codex_app_server_protocol::NewThreadModelDefaults;
use codex_app_server_protocol::RateLimitSnapshot;
use codex_app_server_protocol::RequestId;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadForkParams;
use codex_app_server_protocol::ThreadForkResponse;
use codex_app_server_protocol::ThreadReadParams;
use codex_app_server_protocol::ThreadReadResponse;
use codex_app_server_protocol::ThreadResumeParams;
use codex_app_server_protocol::ThreadResumeResponse;
use codex_app_server_protocol::ThreadSettingsUpdateParams;
use codex_app_server_protocol::ThreadSettingsUpdateResponse;
use codex_app_server_protocol::ThreadSource;
use codex_app_server_protocol::ThreadStartParams;
use codex_app_server_protocol::ThreadStartResponse;
use codex_app_server_protocol::ThreadStartSource;
use codex_app_server_protocol::ThreadStatus;
use codex_app_server_protocol::Turn;
use codex_protocol::ThreadId;
use codex_protocol::config_types::SERVICE_TIER_DEFAULT_REQUEST_VALUE;
use codex_protocol::models::ActivePermissionProfile;
use codex_protocol::models::PermissionProfile;
use codex_protocol::openai_models::ModelPreset;
use codex_utils_absolute_path::AbsolutePathBuf;
use color_eyre::eyre::ContextCompat;
use color_eyre::eyre::Result;
use color_eyre::eyre::WrapErr;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;
use uuid::Uuid;

mod account;
mod params;
mod thread_requests;
mod thread_state;
use params::config_request_overrides_from_config;
use params::permission_profile_id_from_active_profile;
use params::sandbox_mode_from_permission_profile;
use params::thread_cwd_from_config;
use params::thread_fork_params_from_config;
use params::thread_resume_params_from_config;
use params::thread_start_params_from_config;
pub(crate) use params::turn_permissions_overrides;
pub(crate) use thread_state::app_server_rate_limit_snapshots;
use thread_state::display_permission_profile_from_thread_response;
use thread_state::started_thread_from_fork_response;
use thread_state::started_thread_from_resume_response;
use thread_state::started_thread_from_start_response;
pub(crate) use thread_state::thread_session_state_from_thread_response;

const JSONRPC_INVALID_REQUEST: i64 = -32600;
const JSONRPC_METHOD_NOT_FOUND: i64 = -32601;
pub(crate) const EXTERNAL_AGENT_CONFIG_IMPORT_IN_PROGRESS_MESSAGE: &str =
    "A previous Claude Code import is still running. Wait for it to finish before importing again.";
const THREAD_SETTINGS_UPDATE_METHOD: &str = "thread/settings/update";

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum ForkGoalContinuation {
    StartIfIdle,
    DeferUntilNextTurn,
}

enum ThreadForkBoundary {
    FullHistory,
    BeforeTurn(String),
}

fn bootstrap_request_error(context: &'static str, err: TypedRequestError) -> color_eyre::Report {
    color_eyre::eyre::eyre!("{context}: {err}")
}

fn is_thread_settings_update_unsupported(source: &JSONRPCErrorError) -> bool {
    source.code == JSONRPC_METHOD_NOT_FOUND
        || (source.code == JSONRPC_INVALID_REQUEST
            && source.message.contains(THREAD_SETTINGS_UPDATE_METHOD))
}

/// Data collected during the TUI bootstrap phase that the main event loop
/// needs to configure the UI, telemetry, and initial rate-limit prefetch.
///
/// Rate-limit snapshots are intentionally **not** included here; they are
/// fetched asynchronously after bootstrap returns so that the TUI can render
/// its first frame without waiting for the rate-limit round-trip.
pub(crate) struct AppServerBootstrap {
    pub(crate) default_model: String,
    pub(crate) available_models: Vec<ModelPreset>,
}

pub(crate) struct AppServerSession {
    pub(crate) writer_handoff: writer_handoff::WriterHandoff,
    deferred_events: std::collections::VecDeque<AppServerEvent>,
    client: AppServerClient,
    next_request_id: i64,
    remote_cwd_override: Option<PathBuf>,
    cloud_environment: Option<String>,
    thread_params_mode: ThreadParamsMode,
    thread_settings_update_supported: Arc<AtomicBool>,
    available_models: std::sync::RwLock<Vec<ModelPreset>>,
    managed_new_thread_defaults: Option<NewThreadModelDefaults>,
    launch_overrides: ConfigOverrides,
    external_agent_config_import_completion_pending: AtomicBool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum ThreadParamsMode {
    Embedded,
    Remote,
    Cloud,
}

impl ThreadParamsMode {
    fn workspace_roots_from_config(
        self,
        config: &Config,
    ) -> Option<Vec<codex_utils_path_uri::LegacyAppPathString>> {
        match self {
            Self::Embedded => Some(codex_utils_path_uri::LegacyAppPathString::from_abs_paths(
                &config.workspace_roots,
            )),
            Self::Remote | Self::Cloud => None,
        }
    }

    fn model_provider_from_config(self, config: &Config) -> Option<String> {
        match self {
            Self::Embedded => Some(config.model_provider_id.clone()),
            Self::Remote => provider_selection::explicit_provider(config),
            Self::Cloud => None,
        }
    }
}

#[derive(Debug)]
pub(crate) struct AppServerStartedThread {
    pub(crate) session: ThreadSessionState,
    pub(crate) thread_status: ThreadStatus,
    pub(crate) turns: Vec<Turn>,
    pub(crate) timeline: Option<timeline::ThreadTimeline>,
    pub(crate) agent_threads: Vec<Thread>,
    pub(crate) agent_history_task: Option<AgentHistoryTask>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum TurnPermissionsOverride {
    /// Leave the app-server thread's sticky permission profile unchanged.
    Preserve,
    /// Select a named or built-in profile by id.
    ActiveProfile(ActivePermissionProfile),
    /// Apply a user-selected legacy/custom permission profile.
    LegacySandbox(PermissionProfile),
}

impl AppServerSession {
    pub(crate) fn new(client: AppServerClient, thread_params_mode: ThreadParamsMode) -> Self {
        let thread_params_mode = if matches!(&client, AppServerClient::Cloud(_)) {
            ThreadParamsMode::Cloud
        } else {
            thread_params_mode
        };
        Self {
            writer_handoff: Default::default(),
            client,
            deferred_events: Default::default(),
            next_request_id: 1,
            remote_cwd_override: None,
            cloud_environment: None,
            thread_params_mode,
            thread_settings_update_supported: Arc::new(AtomicBool::new(true)),
            available_models: std::sync::RwLock::default(),
            managed_new_thread_defaults: None,
            launch_overrides: ConfigOverrides::default(),
            external_agent_config_import_completion_pending: AtomicBool::new(false),
        }
    }

    pub(crate) fn with_cloud_environment(mut self, environment: Option<String>) -> Self {
        self.cloud_environment = environment;
        self
    }

    pub(crate) fn with_remote_cwd_override(mut self, remote_cwd_override: Option<PathBuf>) -> Self {
        self.remote_cwd_override = remote_cwd_override;
        self
    }

    pub(crate) fn remote_cwd_override(&self) -> Option<&std::path::Path> {
        self.remote_cwd_override.as_deref()
    }

    pub(crate) fn uses_remote_workspace(&self) -> bool {
        matches!(
            self.thread_params_mode,
            ThreadParamsMode::Remote | ThreadParamsMode::Cloud
        )
    }

    pub(crate) fn uses_embedded_app_server(&self) -> bool {
        matches!(&self.client, AppServerClient::InProcess(_))
    }

    pub(crate) fn codex_home_path(
        &self,
        local_codex_home: &AbsolutePathBuf,
    ) -> Option<AppServerPath> {
        self.client.codex_home(local_codex_home)
    }

    pub(crate) async fn bootstrap(&mut self, config: &Config) -> Result<AppServerBootstrap> {
        let requirements_request_id = self.next_request_id();
        let requirements = read_model_requirements(&self.request_handle(), requirements_request_id)
            .await
            .map_err(|error| {
                bootstrap_request_error(
                    "configRequirements/read failed during TUI bootstrap",
                    error,
                )
            })?;
        self.managed_new_thread_defaults = requirements
            .as_ref()
            .and_then(|response| response.requirements.as_ref())
            .and_then(|requirements| requirements.models.as_ref())
            .and_then(|models| models.new_thread.clone());
        let mut available_models = load_models(
            self.request_handle(),
            provider_selection::explicit_provider(config).as_deref(),
        )
        .await?;
        if let Some(requirements) = &requirements {
            service_tier_resolution::constrain_server_service_tiers(
                &mut available_models,
                requirements,
            );
        }
        let default_model = config
            .model
            .clone()
            .filter(|_| self.thread_params_mode != ThreadParamsMode::Cloud)
            .or_else(|| {
                available_models
                    .iter()
                    .find(|model| model.is_default)
                    .map(|model| model.model.clone())
            })
            .or_else(|| available_models.first().map(|model| model.model.clone()))
            .wrap_err("model/list returned no models for TUI bootstrap")?;
        self.replace_available_models(available_models.clone());

        Ok(AppServerBootstrap {
            default_model,
            available_models,
        })
    }

    pub(crate) fn managed_new_thread_defaults(&self) -> Option<&NewThreadModelDefaults> {
        self.managed_new_thread_defaults.as_ref()
    }

    pub(crate) fn prepend_events(&mut self, events: impl IntoIterator<Item = AppServerEvent>) {
        let mut pending = events
            .into_iter()
            .collect::<std::collections::VecDeque<_>>();
        pending.append(&mut self.deferred_events);
        self.deferred_events = pending;
    }

    pub(crate) async fn next_event(&mut self) -> Option<AppServerEvent> {
        if let Some(event) = self.deferred_events.pop_front() {
            return Some(event);
        }
        self.client.next_event().await
    }

    #[cfg(test)]
    pub(crate) async fn start_thread(&mut self, config: &Config) -> Result<AppServerStartedThread> {
        self.start_thread_with_session_start_source(
            config, /*session_start_source*/ None, /*model_provider_override*/ None,
            /*workspace_roots*/ None,
        )
        .await
    }

    pub(crate) async fn start_thread_with_session_start_source(
        &mut self,
        config: &Config,
        session_start_source: Option<ThreadStartSource>,
        model_provider_override: Option<&str>,
        workspace_roots: Option<&[std::path::PathBuf]>,
    ) -> Result<AppServerStartedThread> {
        let mut session_config = config.clone();
        if session_start_source == Some(ThreadStartSource::Startup)
            && self.thread_params_mode != ThreadParamsMode::Cloud
        {
            new_thread_defaults::apply_server_startup_settings(self, &mut session_config).await?;
        }
        self.start_prepared_thread(
            config,
            session_config,
            session_start_source,
            model_provider_override,
            workspace_roots,
        )
        .await
    }

    pub(crate) fn start_prepared_thread(
        &mut self,
        config: &Config,
        mut session_config: Config,
        session_start_source: Option<ThreadStartSource>,
        model_provider_override: Option<&str>,
        workspace_roots: Option<&[std::path::PathBuf]>,
    ) -> impl std::future::Future<Output = Result<AppServerStartedThread>> + Send + 'static {
        let request_id = self.next_request_id();
        let provider_override = model_provider_override
            .or(self.launch_overrides.model_provider.as_deref())
            .map(|provider| {
                config
                    .config_layer_stack
                    .required_model_provider()
                    .unwrap_or(provider)
            });
        new_thread_defaults::apply_managed_new_thread_defaults(
            &mut session_config,
            self.managed_new_thread_defaults(),
            &self.launch_overrides,
            provider_override,
        );
        let session_config = self.session_config_with_effective_service_tier(&session_config);
        let mut params = thread_start_params_from_config(
            &session_config,
            self.thread_params_mode(),
            self.remote_cwd_override.as_deref(),
            session_start_source,
        );
        if self.thread_params_mode != ThreadParamsMode::Cloud
            && let Some(provider) = provider_override
        {
            params.model_provider = Some(provider.to_owned());
        }
        if let Some(roots) = workspace_roots
            && let Some(first) = roots.first()
        {
            params.cwd = Some(first.display().to_string());
            params.runtime_workspace_roots = Some(
                roots
                    .iter()
                    .map(|p| codex_utils_path_uri::LegacyAppPathString::from_path(p))
                    .collect(),
            );
        }
        let handle = self.request_handle();
        let mode = self.thread_params_mode();
        let config = config.clone();
        let environment = self.cloud_environment.clone();
        async move {
            let response: ThreadStartResponse = match environment {
                Some(id) if mode == ThreadParamsMode::Cloud => {
                    handle
                        .start_cloud_thread_with_environment(
                            request_id,
                            params,
                            codex_app_server_client::EnvironmentSelection::Saved(id),
                        )
                        .await
                }
                _ => {
                    handle
                        .request_typed(ClientRequest::ThreadStart { request_id, params })
                        .await
                }
            }
            .map_err(|err| bootstrap_request_error("thread/start failed in TUI", err))?;
            started_thread_from_start_response(response, &config, mode).await
        }
    }

    pub(crate) async fn resume_thread(
        &mut self,
        config: Config,
        thread_id: ThreadId,
    ) -> Result<AppServerStartedThread> {
        self.validate_remote_history_permissions(&config, "resuming")?;
        let request_id = self.next_request_id();
        let settings = self.resume_settings(&config);
        let session_config = if settings.model == ResumeModelSettings::RestoreFromThread {
            config.clone()
        } else {
            self.session_config_with_effective_service_tier(&config)
        };
        background::resume_thread(background::BackgroundThreadResume {
            writer_handoff: self.writer_handoff.clone(),
            request_handle: self.request_handle(),
            config,
            session_config,
            thread_id,
            thread_params_mode: self.thread_params_mode(),
            remote_cwd_override: self.remote_cwd_override.clone(),
            request_id,
            settings,
        })
        .await
    }

    pub(crate) async fn fork_thread(
        &mut self,
        config: Config,
        thread_id: ThreadId,
    ) -> Result<AppServerStartedThread> {
        self.fork_thread_with_boundary(
            config,
            thread_id,
            ThreadForkBoundary::FullHistory,
            ForkGoalContinuation::StartIfIdle,
        )
        .await
    }

    pub(crate) async fn fork_thread_before_turn(
        &mut self,
        config: Config,
        thread_id: ThreadId,
        before_turn_id: String,
        goal_continuation: ForkGoalContinuation,
    ) -> Result<AppServerStartedThread> {
        self.fork_thread_with_boundary(
            config,
            thread_id,
            ThreadForkBoundary::BeforeTurn(before_turn_id),
            goal_continuation,
        )
        .await
    }

    async fn fork_thread_with_boundary(
        &mut self,
        config: Config,
        thread_id: ThreadId,
        boundary: ThreadForkBoundary,
        goal_continuation: ForkGoalContinuation,
    ) -> Result<AppServerStartedThread> {
        self.validate_remote_history_permissions(&config, "forking")?;
        if self.thread_params_mode == ThreadParamsMode::Cloud {
            color_eyre::eyre::bail!("Cloud conversations cannot be forked in the TUI yet.");
        }
        let before_turn_id = match boundary {
            ThreadForkBoundary::FullHistory => None,
            ThreadForkBoundary::BeforeTurn(turn_id) => Some(turn_id),
        };
        let request_id = self.next_request_id();
        let session_config = self.session_config_with_effective_service_tier(&config);
        let response: ThreadForkResponse = self
            .client
            .request_typed(ClientRequest::ThreadFork {
                request_id,
                params: ThreadForkParams {
                    last_turn_id: None,
                    before_turn_id,
                    defer_goal_continuation: goal_continuation
                        == ForkGoalContinuation::DeferUntilNextTurn,
                    ..thread_fork_params_from_config(
                        session_config,
                        thread_id,
                        self.thread_params_mode(),
                        self.remote_cwd_override.as_deref(),
                    )
                },
            })
            .await
            .map_err(|err| {
                bootstrap_request_error("thread/fork failed during TUI bootstrap", err)
            })?;
        let fork_parent_title = self
            .fork_parent_title_from_app_server(response.thread.forked_from_id.as_deref())
            .await;
        let mut started =
            started_thread_from_fork_response(response, &config, self.thread_params_mode()).await?;
        started.session.fork_parent_title = fork_parent_title;
        started.timeline =
            timeline::load_thread_timeline(&self.request_handle(), started.session.thread_id)
                .await?;
        Ok(started)
    }

    pub(crate) fn thread_params_mode(&self) -> ThreadParamsMode {
        self.thread_params_mode
    }

    pub(crate) fn replace_available_models(&self, models: Vec<ModelPreset>) {
        *self
            .available_models
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = models;
    }

    fn session_config_with_effective_service_tier(&self, config: &Config) -> Config {
        let available_models = self
            .available_models
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(model) = config.model.as_deref().or_else(|| {
            available_models
                .iter()
                .find(|model| model.is_default)
                .or_else(|| available_models.first())
                .map(|model| model.model.as_str())
        }) else {
            return config.clone();
        };
        let mut session_config = config.clone();
        match service_tier_resolution::service_tier_update_for_core(
            config,
            model,
            &available_models,
        ) {
            Some(Some(service_tier)) => {
                session_config.service_tier = Some(service_tier);
                session_config.notices.fast_default_opt_out = None;
            }
            Some(None) => {
                session_config.service_tier = Some(SERVICE_TIER_DEFAULT_REQUEST_VALUE.to_string());
                session_config.notices.fast_default_opt_out = None;
            }
            None => {
                session_config.service_tier = None;
                session_config.notices.fast_default_opt_out = None;
            }
        }
        session_config
    }

    async fn fork_parent_title_from_app_server(
        &mut self,
        forked_from_id: Option<&str>,
    ) -> Option<String> {
        let forked_from_id = forked_from_id?;
        let forked_from_id = match ThreadId::from_string(forked_from_id) {
            Ok(thread_id) => thread_id,
            Err(err) => {
                tracing::warn!("Failed to parse fork parent thread id from app server: {err}");
                return None;
            }
        };

        match self
            .thread_read(forked_from_id, /*include_turns*/ false)
            .await
        {
            Ok(thread) => thread.name,
            Err(err) => {
                tracing::warn!("Failed to read fork parent metadata from app server: {err}");
                None
            }
        }
    }

    pub(crate) async fn reject_server_request(
        &self,
        request_id: RequestId,
        error: JSONRPCErrorError,
    ) -> std::io::Result<()> {
        self.client.reject_server_request(request_id, error).await
    }

    pub(crate) async fn resolve_server_request(
        &self,
        request_id: RequestId,
        result: serde_json::Value,
    ) -> std::io::Result<()> {
        self.client.resolve_server_request(request_id, result).await
    }

    pub(crate) async fn shutdown(self) -> std::io::Result<()> {
        self.client.shutdown().await
    }

    pub(crate) fn request_handle(&self) -> AppServerRequestHandle {
        self.client.request_handle()
    }

    fn next_request_id(&mut self) -> RequestId {
        let request_id = self.next_request_id;
        self.next_request_id += 1;
        RequestId::Integer(request_id)
    }
}

pub(crate) async fn start_thread_with_request_handle(
    request_handle: AppServerRequestHandle,
    config: Config,
    thread_params_mode: ThreadParamsMode,
    remote_cwd_override: Option<PathBuf>,
) -> Result<AppServerStartedThread> {
    let response: ThreadStartResponse = request_handle
        .request_typed(ClientRequest::ThreadStart {
            request_id: RequestId::String(format!("startup-thread-start-{}", Uuid::new_v4())),
            params: thread_start_params_from_config(
                &config,
                thread_params_mode,
                remote_cwd_override.as_deref(),
                /*session_start_source*/ None,
            ),
        })
        .await
        .map_err(|err| bootstrap_request_error("thread/start failed during TUI bootstrap", err))?;
    started_thread_from_start_response(response, &config, thread_params_mode).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::legacy_core::config::ConfigBuilder;
    use crate::legacy_core::config::ConfigOverrides;
    use codex_app_server_protocol::ThreadStatus;
    use codex_app_server_protocol::Turn;
    use codex_app_server_protocol::TurnStatus;
    use codex_features::Feature;
    use codex_protocol::config_types::Personality;
    use codex_protocol::config_types::ReasoningSummary;
    use codex_protocol::config_types::ServiceTier;
    use codex_protocol::config_types::Verbosity;
    use codex_protocol::config_types::WebSearchMode;
    use codex_protocol::models::BUILT_IN_PERMISSION_PROFILE_READ_ONLY;
    use codex_protocol::models::BUILT_IN_PERMISSION_PROFILE_WORKSPACE;
    use codex_protocol::models::ManagedFileSystemPermissions;
    use codex_protocol::openai_models::ReasoningEffort;
    use codex_protocol::permissions::FileSystemAccessMode;
    use codex_protocol::permissions::FileSystemPath;
    use codex_protocol::permissions::FileSystemSandboxEntry;
    use codex_protocol::permissions::FileSystemSpecialPath;
    use codex_protocol::permissions::NetworkSandboxPolicy;
    use codex_utils_absolute_path::test_support::PathBufExt;
    use codex_utils_absolute_path::test_support::test_path_buf;
    use codex_utils_path_uri::LegacyAppPathString;
    use pretty_assertions::assert_eq;
    use tempfile::TempDir;

    async fn build_config(temp_dir: &TempDir) -> Config {
        ConfigBuilder::default()
            .codex_home(temp_dir.path().to_path_buf())
            .build()
            .await
            .expect("config should build")
    }

    fn rate_limit_snapshot(limit_id: &str) -> RateLimitSnapshot {
        RateLimitSnapshot {
            normal_model_slug: None,
            spend_control_reached: None,

            limit_id: Some(limit_id.to_string()),
            limit_name: None,
            primary: Some(codex_app_server_protocol::RateLimitWindow {
                used_percent: 0,
                window_duration_mins: Some(10_080),
                resets_at: None,
            }),
            secondary: None,
            credits: None,
            individual_limit: None,
            plan_type: None,
            rate_limit_reached_type: None,
        }
    }

    #[test]
    fn app_server_rate_limit_snapshots_deduplicates_top_level_limit_from_map() {
        let response = GetAccountRateLimitsResponse {
            account_id: None,
            ordinary_usage_allowed: None,
            rate_limit_upsell: None,

            rate_limits: rate_limit_snapshot("codex"),
            rate_limits_by_limit_id: Some(HashMap::from([
                ("codex".to_string(), rate_limit_snapshot("codex")),
                ("other".to_string(), rate_limit_snapshot("other")),
            ])),
            rate_limit_reset_credits: None,
        };

        let snapshots = app_server_rate_limit_snapshots(response);

        assert_eq!(
            snapshots
                .iter()
                .map(|snapshot| snapshot.limit_id.as_deref())
                .collect::<Vec<_>>(),
            vec![Some("codex"), Some("other")]
        );
    }

    #[test]
    fn thread_settings_update_compat_detects_unsupported_errors() {
        let cases = [
            (JSONRPC_METHOD_NOT_FOUND, "method not found", true),
            (
                JSONRPC_INVALID_REQUEST,
                "thread/settings/update requires experimentalApi capability",
                true,
            ),
            (
                JSONRPC_INVALID_REQUEST,
                "Invalid request: unknown variant `thread/settings/update`",
                true,
            ),
            (JSONRPC_INVALID_REQUEST, "invalid thread id", false),
        ];

        for (code, message, expected) in cases {
            let source = JSONRPCErrorError {
                code,
                data: None,
                message: message.to_string(),
            };
            assert_eq!(
                is_thread_settings_update_unsupported(&source),
                expected,
                "{message}"
            );
        }
    }

    #[tokio::test]
    async fn thread_start_params_include_cwd_for_embedded_sessions() {
        let temp_dir = tempfile::tempdir().expect("tempdir");
        let config = ConfigBuilder::default()
            .codex_home(temp_dir.path().to_path_buf())
            .harness_overrides(ConfigOverrides {
                default_permissions: Some(BUILT_IN_PERMISSION_PROFILE_WORKSPACE.to_string()),
                ..ConfigOverrides::default()
            })
            .build()
            .await
            .expect("config should build");

        let params = thread_start_params_from_config(
            &config,
            ThreadParamsMode::Embedded,
            /*remote_cwd_override*/ None,
            /*session_start_source*/ None,
        );

        assert_eq!(params.cwd, Some(config.cwd.to_string_lossy().to_string()));
        assert_eq!(
            params.runtime_workspace_roots,
            Some(codex_utils_path_uri::LegacyAppPathString::from_abs_paths(
                &config.workspace_roots
            ))
        );
        assert_eq!(params.sandbox, None);
        assert_eq!(
            params.permissions,
            config
                .permissions
                .active_permission_profile()
                .map(permission_profile_id_from_active_profile)
        );
        assert_eq!(params.model_provider, Some(config.model_provider_id));
        assert_eq!(params.thread_source, Some(ThreadSource::User));
    }

    #[tokio::test]
    async fn thread_start_params_can_mark_clear_source() {
        let temp_dir = tempfile::tempdir().expect("tempdir");
        let config = build_config(&temp_dir).await;

        let params = thread_start_params_from_config(
            &config,
            ThreadParamsMode::Embedded,
            /*remote_cwd_override*/ None,
            Some(ThreadStartSource::Clear),
        );

        assert_eq!(params.session_start_source, Some(ThreadStartSource::Clear));
    }

    #[test]
    fn embedded_turn_permissions_use_active_profile_selection() {
        let cwd = test_path_buf("/workspace/project").abs();
        let active_permission_profile =
            ActivePermissionProfile::new(BUILT_IN_PERMISSION_PROFILE_WORKSPACE);
        let expected_permissions =
            permission_profile_id_from_active_profile(active_permission_profile.clone());

        let (sandbox_policy, permissions) = turn_permissions_overrides(
            TurnPermissionsOverride::ActiveProfile(active_permission_profile),
            cwd.as_path(),
        );

        assert_eq!(sandbox_policy, None);
        assert_eq!(permissions, Some(expected_permissions));
    }

    #[test]
    fn embedded_turn_permissions_select_profile_id_only() {
        let cwd = test_path_buf("/workspace/project").abs();
        let active_permission_profile =
            ActivePermissionProfile::new(BUILT_IN_PERMISSION_PROFILE_WORKSPACE);

        let (sandbox_policy, permissions) = turn_permissions_overrides(
            TurnPermissionsOverride::ActiveProfile(active_permission_profile),
            cwd.as_path(),
        );

        assert_eq!(sandbox_policy, None);
        assert_eq!(
            permissions,
            Some(BUILT_IN_PERMISSION_PROFILE_WORKSPACE.to_string())
        );
    }

    #[test]
    fn turn_permissions_preserve_thread_permissions_without_override() {
        let cwd = test_path_buf("/workspace/project").abs();

        let (sandbox_policy, permissions) =
            turn_permissions_overrides(TurnPermissionsOverride::Preserve, cwd.as_path());

        assert_eq!(sandbox_policy, None);
        assert_eq!(permissions, None);
    }

    #[test]
    fn legacy_turn_permissions_project_to_sandbox_when_explicitly_overridden() {
        let cwd = test_path_buf("/workspace/project").abs();

        let (sandbox_policy, permissions) = turn_permissions_overrides(
            TurnPermissionsOverride::LegacySandbox(PermissionProfile::read_only()),
            cwd.as_path(),
        );

        assert_eq!(
            sandbox_policy,
            Some(codex_app_server_protocol::SandboxPolicy::ReadOnly {
                network_access: false
            })
        );
        assert_eq!(permissions, None);
    }

    #[test]
    fn remote_turn_permissions_preserve_active_profile_selection() {
        let cwd = test_path_buf("/workspace/project").abs();
        let active_permission_profile = ActivePermissionProfile::new("strict");
        let expected_permissions =
            permission_profile_id_from_active_profile(active_permission_profile.clone());

        let (sandbox_policy, permissions) = turn_permissions_overrides(
            TurnPermissionsOverride::ActiveProfile(active_permission_profile),
            cwd.as_path(),
        );

        assert_eq!(sandbox_policy, None);
        assert_eq!(permissions, Some(expected_permissions));
    }

    #[tokio::test]
    async fn thread_lifecycle_params_omit_cwd_without_remote_override_for_remote_sessions() {
        let temp_dir = tempfile::tempdir().expect("tempdir");
        let config = build_config(&temp_dir).await;
        let thread_id = ThreadId::new();
        let expected_sandbox = sandbox_mode_from_permission_profile(
            &config.permissions.effective_permission_profile(),
            config.cwd.as_path(),
        );
        let expected_runtime_workspace_roots = None;

        let start = thread_start_params_from_config(
            &config,
            ThreadParamsMode::Remote,
            /*remote_cwd_override*/ None,
            /*session_start_source*/ None,
        );
        let resume = thread_resume_params_from_config(
            config.clone(),
            thread_id,
            ThreadParamsMode::Remote,
            /*remote_cwd_override*/ None,
            ResumeModelSettings::OverrideFromCurrentConfig,
            ResumePermissions::CURRENT_CONFIG,
        );
        let fork = thread_fork_params_from_config(
            config,
            thread_id,
            ThreadParamsMode::Remote,
            /*remote_cwd_override*/ None,
        );

        assert_eq!(start.cwd, None);
        assert_eq!(resume.cwd, None);
        assert_eq!(fork.cwd, None);
        assert_eq!(
            start.runtime_workspace_roots,
            expected_runtime_workspace_roots
        );
        assert_eq!(
            resume.runtime_workspace_roots,
            expected_runtime_workspace_roots
        );
        assert_eq!(
            fork.runtime_workspace_roots,
            expected_runtime_workspace_roots
        );
        assert_eq!(start.model_provider, None);
        assert_eq!(resume.model_provider, None);
        assert_eq!(fork.model_provider, None);
        assert_eq!(start.sandbox, expected_sandbox);
        assert_eq!(resume.sandbox, None);
        assert_eq!(fork.sandbox, expected_sandbox);
        assert_eq!(start.permissions, None);
        assert_eq!(resume.permissions, None);
        assert_eq!(fork.permissions, None);
        assert_eq!(start.thread_source, Some(ThreadSource::User));
        assert_eq!(fork.thread_source, Some(ThreadSource::User));
    }

    #[test]
    fn sandbox_mode_does_not_project_non_cwd_write_roots_for_remote_sessions() {
        let cwd = test_path_buf("/workspace/project").abs();
        let extra_root = test_path_buf("/workspace/cache").abs();
        let permission_profile: PermissionProfile = PermissionProfile::Managed {
            network: NetworkSandboxPolicy::Restricted,
            file_system: ManagedFileSystemPermissions::Restricted {
                entries: vec![
                    FileSystemSandboxEntry {
                        missing_path_behavior: None,

                        path: FileSystemPath::Special {
                            value: FileSystemSpecialPath::Root,
                        },
                        access: FileSystemAccessMode::Read,
                    },
                    FileSystemSandboxEntry {
                        missing_path_behavior: None,

                        path: FileSystemPath::Path {
                            path: extra_root.into(),
                        },
                        access: FileSystemAccessMode::Write,
                    },
                ],
                glob_scan_max_depth: None,
            },
        };

        assert_eq!(
            sandbox_mode_from_permission_profile(&permission_profile, cwd.as_path()),
            Some(codex_app_server_protocol::SandboxMode::ReadOnly)
        );
    }

    #[test]
    fn sandbox_mode_projects_cwd_write_for_remote_sessions() {
        let cwd = test_path_buf("/workspace/project").abs();
        let permission_profile: PermissionProfile = PermissionProfile::Managed {
            network: NetworkSandboxPolicy::Restricted,
            file_system: ManagedFileSystemPermissions::Restricted {
                entries: vec![
                    FileSystemSandboxEntry {
                        missing_path_behavior: None,

                        path: FileSystemPath::Special {
                            value: FileSystemSpecialPath::Root,
                        },
                        access: FileSystemAccessMode::Read,
                    },
                    FileSystemSandboxEntry {
                        missing_path_behavior: None,

                        path: FileSystemPath::Special {
                            value: FileSystemSpecialPath::ProjectRoots { subpath: None },
                        },
                        access: FileSystemAccessMode::Write,
                    },
                ],
                glob_scan_max_depth: None,
            },
        };

        assert_eq!(
            sandbox_mode_from_permission_profile(&permission_profile, cwd.as_path()),
            Some(codex_app_server_protocol::SandboxMode::WorkspaceWrite)
        );
    }

    #[tokio::test]
    async fn thread_lifecycle_params_forward_explicit_remote_cwd_override_for_remote_sessions() {
        let temp_dir = tempfile::tempdir().expect("tempdir");
        let config = build_config(&temp_dir).await;
        let thread_id = ThreadId::new();
        let remote_cwd = PathBuf::from("repo/on/server");
        let expected_sandbox = sandbox_mode_from_permission_profile(
            &config.permissions.effective_permission_profile(),
            config.cwd.as_path(),
        );

        let start = thread_start_params_from_config(
            &config,
            ThreadParamsMode::Remote,
            Some(remote_cwd.as_path()),
            /*session_start_source*/ None,
        );
        let resume = thread_resume_params_from_config(
            config.clone(),
            thread_id,
            ThreadParamsMode::Remote,
            Some(remote_cwd.as_path()),
            ResumeModelSettings::OverrideFromCurrentConfig,
            ResumePermissions::CURRENT_CONFIG,
        );
        let fork = thread_fork_params_from_config(
            config,
            thread_id,
            ThreadParamsMode::Remote,
            Some(remote_cwd.as_path()),
        );

        assert_eq!(start.cwd.as_deref(), Some("repo/on/server"));
        assert_eq!(resume.cwd.as_deref(), Some("repo/on/server"));
        assert_eq!(fork.cwd.as_deref(), Some("repo/on/server"));
        assert_eq!(start.model_provider, None);
        assert_eq!(resume.model_provider, None);
        assert_eq!(fork.model_provider, None);
        assert_eq!(start.sandbox, expected_sandbox);
        assert_eq!(resume.sandbox, None);
        assert_eq!(fork.sandbox, expected_sandbox);
        assert_eq!(start.permissions, None);
        assert_eq!(resume.permissions, None);
        assert_eq!(fork.permissions, None);
        assert_eq!(start.thread_source, Some(ThreadSource::User));
        assert_eq!(fork.thread_source, Some(ThreadSource::User));
    }

    #[tokio::test]
    async fn remote_resume_params_preserve_server_roots_with_cross_platform_cwd_override() {
        let temp_dir = tempfile::tempdir().expect("tempdir");
        let config = build_config(&temp_dir).await;
        let remote_cwd = if cfg!(windows) {
            std::path::PathBuf::from("/srv/remote/project")
        } else {
            std::path::PathBuf::from(r"C:\remote\project")
        };

        let resume = thread_resume_params_from_config(
            config,
            ThreadId::new(),
            ThreadParamsMode::Remote,
            Some(remote_cwd.as_path()),
            ResumeModelSettings::OverrideFromCurrentConfig,
            ResumePermissions::CURRENT_CONFIG,
        );

        assert_eq!(resume.cwd, Some(remote_cwd.to_string_lossy().to_string()));
        assert_eq!(resume.runtime_workspace_roots, None);
    }

    #[tokio::test]
    async fn thread_lifecycle_params_forward_config_overrides_and_service_tier() {
        let temp_dir = tempfile::tempdir().expect("tempdir");
        let mut config = ConfigBuilder::default()
            .codex_home(temp_dir.path().to_path_buf())
            .cli_overrides(vec![
                ("model_reasoning_summary".to_string(), "detailed".into()),
                ("model_verbosity".to_string(), "low".into()),
                ("personality".to_string(), "pragmatic".into()),
                ("web_search".to_string(), "disabled".into()),
                (
                    "suppress_unstable_features_warning".to_string(),
                    true.into(),
                ),
            ])
            .build()
            .await
            .expect("config should build");
        config.model_reasoning_effort = Some(ReasoningEffort::High);
        config.model_reasoning_summary = Some(ReasoningSummary::Detailed);
        config.model_verbosity = Some(Verbosity::Low);
        config.personality = Some(Personality::Pragmatic);
        config
            .web_search_mode
            .set(WebSearchMode::Disabled)
            .expect("test web search mode should be allowed");
        config.bypass_hook_trust = true;
        config.suppress_unstable_features_warning = true;
        config.service_tier = Some(ServiceTier::Fast.request_value().to_string());
        let thread_id = ThreadId::new();

        let start = thread_start_params_from_config(
            &config,
            ThreadParamsMode::Embedded,
            /*remote_cwd_override*/ None,
            /*session_start_source*/ None,
        );
        let resume = thread_resume_params_from_config(
            config.clone(),
            thread_id,
            ThreadParamsMode::Embedded,
            /*remote_cwd_override*/ None,
            ResumeModelSettings::OverrideFromCurrentConfig,
            ResumePermissions::CURRENT_CONFIG,
        );
        let fork = thread_fork_params_from_config(
            config,
            thread_id,
            ThreadParamsMode::Embedded,
            /*remote_cwd_override*/ None,
        );

        let expected_service_tier = Some(Some(ServiceTier::Fast.request_value().to_string()));
        assert_eq!(start.service_tier, expected_service_tier);
        assert_eq!(resume.service_tier, expected_service_tier);
        assert_eq!(fork.service_tier, expected_service_tier);
        let string = |value: &str| serde_json::Value::String(value.to_string());
        let expected_config = HashMap::from([
            ("model_reasoning_effort".to_string(), string("high")),
            ("model_reasoning_summary".to_string(), string("detailed")),
            ("model_verbosity".to_string(), string("low")),
            ("personality".to_string(), string("pragmatic")),
            ("web_search".to_string(), string("disabled")),
            ("bypass_hook_trust".to_string(), true.into()),
            (
                "suppress_unstable_features_warning".to_string(),
                true.into(),
            ),
        ]);
        assert_eq!(start.config, Some(expected_config.clone()));
        assert_eq!(resume.config, Some(expected_config.clone()));
        assert_eq!(fork.config, Some(expected_config));
    }

    #[tokio::test]
    async fn config_request_overrides_preserve_implicit_personality_default() {
        let temp_dir = tempfile::tempdir().expect("tempdir");
        let mut config = build_config(&temp_dir).await;
        config.personality = None;

        let implicit_overrides =
            config_request_overrides_from_config(&config, ThreadParamsMode::Embedded)
                .expect("config overrides");

        assert!(!implicit_overrides.contains_key("personality"));

        let config = ConfigBuilder::default()
            .codex_home(temp_dir.path().to_path_buf())
            .cli_overrides(vec![("personality".to_string(), "none".into())])
            .build()
            .await
            .expect("config should build");
        let explicit_overrides =
            config_request_overrides_from_config(&config, ThreadParamsMode::Embedded)
                .expect("config overrides");

        assert_eq!(
            explicit_overrides.get("personality"),
            Some(&serde_json::Value::String("none".to_string()))
        );
    }

    #[tokio::test]
    async fn thread_fork_params_forward_instruction_overrides() {
        let temp_dir = tempfile::tempdir().expect("tempdir");
        let mut config = build_config(&temp_dir).await;
        config.base_instructions = Some("Base override.".to_string());
        config.developer_instructions = Some("Developer override.".to_string());
        let thread_id = ThreadId::new();

        let params = thread_fork_params_from_config(
            config,
            thread_id,
            ThreadParamsMode::Embedded,
            /*remote_cwd_override*/ None,
        );

        assert_eq!(params.base_instructions.as_deref(), Some("Base override."));
        assert_eq!(
            params.developer_instructions.as_deref(),
            Some("Developer override.")
        );
    }

    #[tokio::test]
    async fn terminal_visualization_instructions_are_gated_for_all_tui_thread_flows() {
        let temp_dir = tempfile::tempdir().expect("tempdir");
        let mut config = build_config(&temp_dir).await;
        config.developer_instructions = Some("Developer override.".to_string());
        let thread_id = ThreadId::new();

        let control_start = thread_start_params_from_config(
            &config,
            ThreadParamsMode::Embedded,
            /*remote_cwd_override*/ None,
            /*session_start_source*/ None,
        );
        let control_resume = thread_resume_params_from_config(
            config.clone(),
            thread_id,
            ThreadParamsMode::Embedded,
            /*remote_cwd_override*/ None,
            ResumeModelSettings::OverrideFromCurrentConfig,
            ResumePermissions::CURRENT_CONFIG,
        );
        let control_fork = thread_fork_params_from_config(
            config.clone(),
            thread_id,
            ThreadParamsMode::Embedded,
            /*remote_cwd_override*/ None,
        );

        assert_eq!(control_start.developer_instructions, None);
        assert_eq!(control_resume.developer_instructions, None);
        assert_eq!(
            control_fork.developer_instructions.as_deref(),
            Some("Developer override.")
        );

        let _ = config
            .features
            .enable(Feature::TerminalVisualizationInstructions);
        let treatment_start = thread_start_params_from_config(
            &config,
            ThreadParamsMode::Embedded,
            /*remote_cwd_override*/ None,
            /*session_start_source*/ None,
        );
        let treatment_resume = thread_resume_params_from_config(
            config.clone(),
            thread_id,
            ThreadParamsMode::Embedded,
            /*remote_cwd_override*/ None,
            ResumeModelSettings::OverrideFromCurrentConfig,
            ResumePermissions::CURRENT_CONFIG,
        );
        let treatment_fork = thread_fork_params_from_config(
            config,
            thread_id,
            ThreadParamsMode::Embedded,
            /*remote_cwd_override*/ None,
        );
        let expected = format!(
            "Developer override.\n\n{}",
            crate::terminal_visualization_instructions::TERMINAL_VISUALIZATION_INSTRUCTIONS
        );

        assert_eq!(
            treatment_start.developer_instructions.as_deref(),
            Some(expected.as_str())
        );
        assert_eq!(
            treatment_resume.developer_instructions.as_deref(),
            Some(expected.as_str())
        );
        assert_eq!(
            treatment_fork.developer_instructions.as_deref(),
            Some(expected.as_str())
        );
    }

    #[tokio::test]
    async fn resume_response_restores_turns_from_thread_items() {
        let temp_dir = tempfile::tempdir().expect("tempdir");
        let config = build_config(&temp_dir).await;
        let thread_id = ThreadId::new();
        let forked_from_id = ThreadId::new();
        let read_only_profile = PermissionProfile::read_only();
        let response = ThreadResumeResponse {
            collaboration_mode: None,

            disabled_plugin_ids: Vec::new(),

            thread: codex_app_server_protocol::Thread {
                attached_to_thread_id: None,
                daybreak_program_propagation_enrolled: None,
                model: None,
                reasoning_effort: None,
                environments: None,
                section: None,
                section_entered_at: None,
                project_id: None,
                originator: None,
                can_accept_direct_input: None,
                daybreak_enabled: None,

                id: thread_id.to_string(),
                extra: None,
                session_id: ThreadId::new().to_string(),
                forked_from_id: Some(forked_from_id.to_string()),
                parent_thread_id: None,
                preview: "hello".to_string(),
                ephemeral: false,
                history_mode: Default::default(),
                model_provider: "openai".to_string(),
                created_at: 1,
                updated_at: 2,
                recency_at: Some(2),
                status: ThreadStatus::Active {
                    active_flags: Vec::new(),
                },
                path: None,
                cwd: test_path_buf("/tmp/project").abs().into(),
                cli_version: "0.0.0".to_string(),
                source: codex_app_server_protocol::SessionSource::Cli,
                thread_source: None,
                agent_nickname: None,
                agent_role: None,
                git_info: None,
                name: None,
                turns: vec![Turn {
                    client_turn_id: None,
                    id: "turn-1".to_string(),
                    root_turn_id: None,
                    items_view: codex_app_server_protocol::TurnItemsView::Full,
                    items: vec![
                        codex_app_server_protocol::ThreadItem::untimed(
                            codex_app_server_protocol::ThreadItemPayload::UserMessage {
                                id: "user-1".to_string(),
                                client_id: None,
                                content: vec![codex_app_server_protocol::UserInput::Text {
                                    text: "hello from history".to_string(),
                                    text_elements: Vec::new(),
                                }],
                            },
                        ),
                        codex_app_server_protocol::ThreadItem::untimed(
                            codex_app_server_protocol::ThreadItemPayload::AgentMessage {
                                moderation: None,
                                questions: None,
                                delivery: None,

                                id: "assistant-1".to_string(),
                                text: "assistant reply".to_string(),
                                phase: None,
                                memory_citation: None,
                            },
                        ),
                    ],
                    status: TurnStatus::InProgress,
                    error: None,
                    started_at: None,
                    completed_at: None,
                    duration_ms: None,
                }],
            },
            model: "gpt-5.4".to_string(),
            model_provider: "openai".to_string(),
            service_tier: None,
            cwd: test_path_buf("/tmp/project").abs().into(),
            runtime_workspace_roots: vec![
                test_path_buf("/tmp/project").abs().into(),
                test_path_buf("/tmp/project/extra").abs().into(),
            ],
            instruction_sources: vec![LegacyAppPathString::from_abs_path(
                &test_path_buf("/tmp/project/AGENTS.md").abs(),
            )],
            approval_policy: codex_app_server_protocol::AskForApproval::Never,
            approvals_reviewer: codex_app_server_protocol::ApprovalsReviewer::User,
            sandbox: read_only_profile
                .to_legacy_sandbox_policy(test_path_buf("/tmp/project").as_path())
                .expect("read-only profile must be legacy-compatible")
                .into(),
            active_permission_profile: None,
            reasoning_effort: None,
            multi_agent_mode: Default::default(),
            initial_turns_page: None,
            turns_backwards_cursor: None,
            items_backwards_cursor: None,
        };

        let started = started_thread_from_resume_response(
            response.clone(),
            &config,
            ThreadParamsMode::Remote,
        )
        .await
        .expect("resume response should map");
        assert_eq!(started.session.forked_from_id, Some(forked_from_id));
        assert_eq!(
            started.session.runtime_workspace_roots,
            response.runtime_workspace_roots
        );
        assert_eq!(
            started.session.instruction_source_paths,
            response.instruction_source_path_uris()
        );
        assert_eq!(started.session.permission_profile, read_only_profile);
        assert_eq!(started.thread_status, response.thread.status);
        assert_eq!(started.turns.len(), 1);
        assert_eq!(started.turns[0], response.thread.turns[0]);

        let embedded_config = ConfigBuilder::default()
            .codex_home(temp_dir.path().join("embedded-codex-home"))
            .harness_overrides(ConfigOverrides {
                default_permissions: Some(BUILT_IN_PERMISSION_PROFILE_WORKSPACE.to_string()),
                ..ConfigOverrides::default()
            })
            .build()
            .await
            .expect("config should build");
        let started = started_thread_from_resume_response(
            response.clone(),
            &embedded_config,
            ThreadParamsMode::Embedded,
        )
        .await
        .expect("embedded resume response should map");
        assert_eq!(started.session.permission_profile, read_only_profile);

        // A resumed chat with no remaining visible history must never be retitled.
        let mut empty = response.clone();
        empty.thread.turns.clear();
        empty.thread.preview.clear();
        empty.thread.forked_from_id = None;
        let resumed = started_thread_from_resume_response(empty, &config, ThreadParamsMode::Remote)
            .await
            .expect("empty resume");
        assert!(!resumed.session.new_for_title);

        let mut empty_roots_response = response;
        empty_roots_response.runtime_workspace_roots = Vec::new();
        let started = started_thread_from_resume_response(
            empty_roots_response,
            &config,
            ThreadParamsMode::Remote,
        )
        .await
        .expect("resume response should map");
        assert_eq!(started.session.runtime_workspace_roots, Vec::new());
    }

    #[tokio::test]
    async fn remote_thread_response_uses_legacy_sandbox_fallback() {
        let temp_dir = tempfile::tempdir().expect("tempdir");
        let config = build_config(&temp_dir).await;
        let cwd = test_path_buf("/tmp/project").abs();
        let sandbox = PermissionProfile::read_only()
            .to_legacy_sandbox_policy(cwd.as_path())
            .expect("read-only profile must be legacy-compatible")
            .into();

        assert_eq!(
            display_permission_profile_from_thread_response(
                &sandbox,
                &LegacyAppPathString::from_path(cwd.as_path()),
                &config,
                ThreadParamsMode::Remote,
            )
            .expect("valid permission profile"),
            PermissionProfile::read_only()
        );
    }

    #[tokio::test]
    async fn embedded_thread_response_uses_local_config_profile() {
        let temp_dir = tempfile::tempdir().expect("tempdir");
        let config = ConfigBuilder::default()
            .codex_home(temp_dir.path().to_path_buf())
            .harness_overrides(ConfigOverrides {
                default_permissions: Some(BUILT_IN_PERMISSION_PROFILE_READ_ONLY.to_string()),
                ..ConfigOverrides::default()
            })
            .build()
            .await
            .expect("config should build");
        let cwd = test_path_buf("/tmp/project").abs();

        assert_eq!(
            display_permission_profile_from_thread_response(
                &codex_app_server_protocol::SandboxPolicy::DangerFullAccess,
                &LegacyAppPathString::from_path(cwd.as_path()),
                &config,
                ThreadParamsMode::Embedded,
            )
            .expect("valid permission profile"),
            PermissionProfile::read_only()
        );
    }

    #[tokio::test]
    async fn session_configured_populates_history_metadata() {
        let temp_dir = tempfile::tempdir().expect("tempdir");
        let config = build_config(&temp_dir).await;
        let thread_id = ThreadId::new();

        let history_config =
            codex_message_history::HistoryConfig::new(config.codex_home.clone(), &config.history);

        codex_message_history::append_entry("older", &thread_id, &history_config)
            .await
            .expect("history append should succeed");
        codex_message_history::append_entry("newer", &thread_id, &history_config)
            .await
            .expect("history append should succeed");

        let session = thread_session_state_from_thread_response(
            &thread_id.to_string(),
            /*forked_from_id*/ None,
            Some("restore".to_string()),
            /*rollout_path*/ None,
            "gpt-5.4".to_string(),
            "openai".to_string(),
            /*service_tier*/ None,
            AskForApproval::Never,
            codex_protocol::config_types::ApprovalsReviewer::User,
            PermissionProfile::read_only(),
            /*active_permission_profile*/ None,
            test_path_buf("/tmp/project").abs().into(),
            Vec::new(),
            Vec::new(),
            /*reasoning_effort*/ None,
            &config,
        )
        .await
        .expect("session should map");

        let metadata = session
            .message_history
            .expect("session should include message-history metadata");
        assert_ne!(metadata.log_id, 0);
        assert_eq!(metadata.entry_count, 2);
    }

    #[tokio::test]
    async fn session_configured_preserves_fork_source_thread_id() {
        let temp_dir = tempfile::tempdir().expect("tempdir");
        let config = build_config(&temp_dir).await;
        let thread_id = ThreadId::new();
        let forked_from_id = ThreadId::new();

        let session = thread_session_state_from_thread_response(
            &thread_id.to_string(),
            Some(forked_from_id.to_string()),
            Some("restore".to_string()),
            /*rollout_path*/ None,
            "gpt-5.4".to_string(),
            "openai".to_string(),
            /*service_tier*/ None,
            AskForApproval::Never,
            codex_protocol::config_types::ApprovalsReviewer::User,
            PermissionProfile::read_only(),
            /*active_permission_profile*/ None,
            test_path_buf("/tmp/project").abs().into(),
            Vec::new(),
            Vec::new(),
            /*reasoning_effort*/ None,
            &config,
        )
        .await
        .expect("session should map");

        assert_eq!(session.forked_from_id, Some(forked_from_id));
    }
}
