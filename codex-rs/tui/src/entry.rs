//! The TUI entry point: parses startup options and launches the application.

use super::AppServerTarget;
use super::LoginStatus;
use super::TUI_LOG_FILE_NAME;
use super::additional_dirs::add_dir_warning_message;
use super::app_exit::AppExitInfo;
use super::app_server_target_for_launch;
use super::app_shell;
use super::can_reuse_implicit_local_daemon;
use super::cli::Cli;
use super::config_cwd_for_app_server_target;
use super::daemon_startup;
use super::init_state_db_for_app_server_target;
use super::load_bootstrap_config_or_exit;
use super::load_config_or_exit;
use super::managed_worktree;
use super::maybe_probe_default_daemon_socket;
use super::oss_selection;
use super::remove_legacy_tui_log_file;
use super::run_ratatui_app;
use super::should_load_configured_environments;
use super::should_show_bedrock_setup_wizard;
use super::tui;
use crate::legacy_core::config::ConfigOverrides;
use crate::legacy_core::config::bootstrap_auth_config;
use crate::legacy_core::config::resolve_oss_provider;
use crate::legacy_core::config::resolve_profile_v2_config_path;
use codex_app_server_client::RemoteAppServerEndpoint;
use codex_app_server_protocol::AskForApproval;
use codex_arg0::Arg0DispatchPaths;
use codex_config::CloudConfigBundleLoader;
use codex_config::LoaderOverrides;
use codex_exec_server::EnvironmentManager;
use codex_exec_server::ExecServerRuntimeOptions;
use codex_login::default_client::originator;
use codex_login::default_client::set_default_client_residency_requirement;
use codex_login::enforce_login_restrictions;
use codex_protocol::config_types::SandboxMode;
use codex_state::log_db;
use codex_utils_home_dir::find_codex_home;
use codex_utils_oss::ensure_oss_provider_ready;
use codex_utils_oss::get_default_model_for_oss_provider;
use std::fs::OpenOptions;
use std::sync::Arc;
use tracing::error;
use tracing_appender::non_blocking;
use tracing_subscriber::EnvFilter;
use tracing_subscriber::prelude::*;

pub async fn run_main(
    mut cli: Cli,
    arg0_paths: Arg0DispatchPaths,
    loader_overrides: LoaderOverrides,
    explicit_remote_endpoint: Option<RemoteAppServerEndpoint>,
) -> std::io::Result<AppExitInfo> {
    cli.cloud
        .validate(
            &cli.shared,
            &cli.config_overrides,
            cli.resume_picker || cli.resume_last || cli.resume_session_id.is_some(),
        )
        .map_err(std::io::Error::other)?;
    if cli.cloud.enabled
        && (cli.approval_policy.is_some()
            || cli.initial_approval_preset.is_some()
            || cli.web_search)
    {
        return Err(std::io::Error::other(
            "--cloud uses server-managed permissions and web search",
        ));
    }
    if cli.cloud.enabled && cli.resume_include_non_interactive {
        return Err(std::io::Error::other(
            "--include-non-interactive is not supported with --cloud",
        ));
    }
    if cli.cloud.enabled && explicit_remote_endpoint.is_some() {
        return Err(std::io::Error::other(
            "--cloud and --remote select different servers",
        ));
    }
    if cli.worktree && explicit_remote_endpoint.is_some() {
        return Err(std::io::Error::other(
            "`--worktree` is only supported for local sessions",
        ));
    }
    if explicit_remote_endpoint.is_some() && !cli.add_dir.is_empty() {
        return Err(std::io::Error::other(
            "--add-dir is not supported with --remote. Configure additional workspace roots on the server.",
        ));
    }
    let strict_config = cli.strict_config;
    let (sandbox_mode, approval_policy) = if cli.dangerously_bypass_approvals_and_sandbox {
        (
            Some(SandboxMode::DangerFullAccess),
            Some(AskForApproval::Never.to_core()),
        )
    } else {
        (
            cli.sandbox_mode.map(Into::<SandboxMode>::into),
            cli.approval_policy.map(Into::into),
        )
    };

    if cli.auto_review {
        let mut config = cli.config_overrides.clone();
        cli.shared.take_auto_review_config_overrides(&mut config);
        if cli.agents_overview {
            cli.config_overrides = config;
        } else {
            cli.initial_approval_preset = Some(crate::InitialApprovalPreset {
                config,
                overrides_root_permissions: false,
            });
        }
    }

    // Map the legacy --search flag to the canonical web_search mode.
    if cli.web_search {
        cli.config_overrides
            .raw_overrides
            .push("web_search=\"live\"".to_string());
    }

    // When using `--oss`, let the bootstrapper pick the model (defaulting to
    // gpt-oss:20b) and ensure it is present locally. Also, force the built‑in
    let raw_overrides = cli.config_overrides.raw_overrides.clone();
    // `oss` model provider.
    let overrides_cli = codex_utils_cli::CliConfigOverrides { raw_overrides };
    let cli_kv_overrides = match overrides_cli.parse_overrides() {
        // Parse `-c` overrides from the CLI.
        Ok(v) => v,
        #[allow(clippy::print_stderr)]
        Err(e) => {
            eprintln!("Error parsing -c overrides: {e}");
            std::process::exit(1);
        }
    };

    if explicit_remote_endpoint.is_some()
        && cli_kv_overrides.iter().any(|(key, value)| {
            key == "sandbox_workspace_write.writable_roots"
                || (key == "sandbox_workspace_write" && value.get("writable_roots").is_some())
        })
    {
        return Err(std::io::Error::other(
            "sandbox_workspace_write.writable_roots overrides are not supported with --remote. Configure additional workspace roots on the server.",
        ));
    }

    // we load config.toml here to determine project state.
    #[allow(clippy::print_stderr)]
    let codex_home = match find_codex_home() {
        Ok(codex_home) => codex_home.to_path_buf(),
        Err(err) => {
            eprintln!("Error finding CODEX_HOME: {err}");
            std::process::exit(1);
        }
    };

    let mut launch_loader_overrides = loader_overrides.clone();
    if let Some(profile_v2) = cli.config_profile_v2.as_ref() {
        let user_config_path = resolve_profile_v2_config_path(&codex_home, profile_v2);
        launch_loader_overrides.user_config_path = Some(user_config_path);
        launch_loader_overrides.user_config_profile = Some(profile_v2.clone());
    }
    let daemon_exclusion = daemon_startup::exclusion(
        &cli,
        &cli_kv_overrides,
        &launch_loader_overrides,
        codex_login::is_workload_identity_selected(),
        std::env::var_os(codex_exec_server::CODEX_EXEC_SERVER_URL_ENV_VAR).as_deref(),
    );
    let reuse_implicit_local_daemon = daemon_exclusion.is_none()
        && can_reuse_implicit_local_daemon(
            &cli_kv_overrides,
            &launch_loader_overrides,
            strict_config,
            cli.bypass_hook_trust,
        );
    let default_daemon = if !cli.cloud.enabled
        && !cli.no_daemon
        && explicit_remote_endpoint.is_none()
        && reuse_implicit_local_daemon
    {
        maybe_probe_default_daemon_socket(&codex_home).await
    } else {
        None
    };
    let mut app_server_target = if cli.cloud.enabled {
        AppServerTarget::Cloud
    } else {
        app_server_target_for_launch(
            explicit_remote_endpoint,
            default_daemon,
            reuse_implicit_local_daemon,
        )
    };
    let remote_cwd_override = cli
        .cwd
        .clone()
        .filter(|_| app_server_target.uses_remote_workspace());

    let local_runtime_paths = ExecServerRuntimeOptions::from_optional_paths(
        arg0_paths.codex_self_exe.clone(),
        arg0_paths.codex_linux_sandbox_exe.clone(),
    )?;
    let embedded_network_policy =
        codex_app_server_client::EmbeddedNetworkPolicy::load(&launch_loader_overrides).await;
    let prepared_environment_manager =
        if should_load_configured_environments(&loader_overrides, &app_server_target) {
            EnvironmentManager::prepare_from_codex_home(&codex_home).await
        } else {
            EnvironmentManager::prepare_from_env().await
        }
        .map_err(std::io::Error::other)?;
    if cli.worktree && prepared_environment_manager.default_environment_is_remote() {
        return Err(std::io::Error::other(
            "`--worktree` is only supported for local sessions",
        ));
    }
    let cwd = cli.cwd.clone();
    let config_cwd = config_cwd_for_app_server_target(
        cwd.as_deref(),
        &app_server_target,
        prepared_environment_manager.default_environment_is_remote(),
    )?;
    let mut loader_overrides = loader_overrides;
    if let Some(profile_v2) = cli.config_profile_v2.as_ref() {
        let user_config_path = resolve_profile_v2_config_path(&codex_home, profile_v2);
        loader_overrides.user_config_path = Some(user_config_path);
        loader_overrides.user_config_profile = Some(profile_v2.clone());
    }
    loader_overrides.ignore_login_requirements = app_server_target.uses_remote_workspace();

    let bootstrap_config = load_bootstrap_config_or_exit(
        &codex_home,
        config_cwd.as_ref(),
        cli_kv_overrides.clone(),
        loader_overrides.clone(),
        strict_config,
        CloudConfigBundleLoader::default(),
    )
    .await;
    let mut cloud_config_bundle = app_server_target
        .cloud_config_bundle_loader(|| {
            bootstrap_auth_config(&codex_home, &bootstrap_config)
                .map(|auth| embedded_network_policy.bind_bootstrap_auth(auth))
        })
        .await?;
    let bootstrap_config_toml = &bootstrap_config.config_toml;

    let cwd_override = if app_server_target.uses_remote_workspace() {
        None
    } else {
        cwd.clone()
    };

    let mut manually_selected_oss_provider = None;
    let model_provider_override = if cli.oss {
        let bootstrap_config_with_cloud_config;
        let config_toml_for_oss = if cli.oss_provider.is_none() {
            // The first load intentionally skips cloud config so we can read
            // auth/base-url settings needed to fetch the bundle. If OSS mode
            // needs a default provider from config, reload with the bundle.
            bootstrap_config_with_cloud_config = load_bootstrap_config_or_exit(
                &codex_home,
                config_cwd.as_ref(),
                cli_kv_overrides.clone(),
                loader_overrides.clone(),
                strict_config,
                cloud_config_bundle.clone(),
            )
            .await;
            &bootstrap_config_with_cloud_config.config_toml
        } else {
            bootstrap_config_toml
        };

        let resolved = resolve_oss_provider(cli.oss_provider.as_deref(), config_toml_for_oss);

        if let Some(provider) = resolved {
            Some(provider)
        } else {
            // No provider configured, prompt the user
            let selection = oss_selection::select_oss_provider().await?;
            let provider = selection.provider;
            if provider == "__CANCELLED__" {
                return Err(std::io::Error::other(
                    "OSS provider selection was cancelled by user",
                ));
            }
            if selection.manually_selected {
                manually_selected_oss_provider = Some(provider.clone());
            }
            Some(provider)
        }
    } else {
        None
    };

    // When using `--oss`, let the bootstrapper pick the model based on selected provider
    let model = if let Some(model) = &cli.model {
        Some(model.clone())
    } else if cli.oss {
        // Use the provider from model_provider_override
        model_provider_override
            .as_ref()
            .and_then(|provider_id| get_default_model_for_oss_provider(provider_id))
            .map(std::borrow::ToOwned::to_owned)
    } else {
        None // No model specified, will use the default.
    };

    let additional_dirs = cli.add_dir.clone();

    let mut overrides = ConfigOverrides {
        model,
        approval_policy,
        sandbox_mode,
        cwd: cwd_override,
        model_provider: model_provider_override.clone(),
        codex_self_exe: arg0_paths.codex_self_exe.clone(),
        codex_linux_sandbox_exe: arg0_paths.codex_linux_sandbox_exe.clone(),
        main_execve_wrapper_exe: arg0_paths.main_execve_wrapper_exe.clone(),
        show_raw_agent_reasoning: cli.oss.then_some(true),
        bypass_hook_trust: cli.bypass_hook_trust.then_some(true),
        additional_writable_roots: additional_dirs,
        ..Default::default()
    };

    let mut config = load_config_or_exit(
        cli_kv_overrides.clone(),
        overrides.clone(),
        loader_overrides.clone(),
        cloud_config_bundle.clone(),
        strict_config,
    )
    .await;

    tui::validate_terminal()?;

    let startup_worktree = if cli.worktree {
        let (prepared, bundle) = managed_worktree::prepare_startup(
            &mut cli,
            config.clone(),
            &mut overrides,
            cli_kv_overrides.clone(),
            loader_overrides.clone(),
            strict_config,
            &app_server_target,
            &arg0_paths,
            cloud_config_bundle.clone(),
            &embedded_network_policy,
        )
        .await
        .map_err(|error| std::io::Error::other(error.to_string()))?;
        config = prepared.config.clone();
        cloud_config_bundle = bundle;
        Some(prepared)
    } else {
        None
    };

    let bedrock_onboarding = !app_server_target.uses_remote_workspace()
        && (config.model_provider.is_amazon_bedrock()
            || should_show_bedrock_setup_wizard(
                LoginStatus::NotAuthenticated,
                &config,
                &AppServerTarget::Embedded,
            ))
        && config
            .auth_config()
            .load_auth(/*enable_codex_api_key_env*/ false)
            .await
            .ok()
            .flatten()
            .is_none();
    app_shell::validate_keymap(&config.tui_keymap)
        .map_err(|error| std::io::Error::new(std::io::ErrorKind::InvalidInput, error))?;
    if bedrock_onboarding {
        app_server_target = AppServerTarget::Embedded;
    }
    let mut daemon_startup_warning = daemon_exclusion.filter(|_| !cli.no_daemon && config.features.enabled(codex_features::Feature::DaemonAutoStart)).map(|reason| format!("Running without the shared background server: {reason} requires an independent session."));
    if config
        .features
        .enabled(codex_features::Feature::DaemonAutoStart)
        && daemon_exclusion.is_none()
        && !app_server_target.uses_remote_workspace()
        && !prepared_environment_manager.default_environment_is_remote()
        && !bedrock_onboarding
    {
        let launch = daemon_startup::start(&config, &cli_kv_overrides).await?;
        app_server_target = launch.target;
        daemon_startup_warning = launch.warning;
    } else if let AppServerTarget::LocalDaemon { endpoint } = &app_server_target {
        let launch =
            daemon_startup::validate_existing(endpoint.clone(), &config, &cli_kv_overrides).await;
        app_server_target = launch.target;
        daemon_startup_warning = launch.warning;
    }
    if matches!(app_server_target, AppServerTarget::Embedded) {
        embedded_network_policy.activate(&mut config);
    }
    let environment_manager = Arc::new(
        prepared_environment_manager
            .build(Some(local_runtime_paths), config.http_client_factory())
            .map_err(std::io::Error::other)?,
    );
    remove_legacy_tui_log_file(config.codex_home.as_path());

    let otel_originator = originator().value;
    let otel = match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        codex_app_server_client::build_otel_provider(
            &config,
            env!("CARGO_PKG_VERSION"),
            /*service_name_override*/ None,
            /*default_analytics_enabled*/ true,
        )
    })) {
        Ok(Ok(otel)) => otel,
        Ok(Err(e)) => {
            #[allow(clippy::print_stderr)]
            {
                eprintln!("Could not create otel exporter: {e}");
            }
            None
        }
        Err(_) => {
            #[allow(clippy::print_stderr)]
            {
                eprintln!("Could not create otel exporter: panicked during initialization");
            }
            None
        }
    };
    if let Some(metrics) = otel.as_ref().and_then(codex_otel::OtelProvider::metrics) {
        let _ = codex_otel::record_process_start_once(metrics, otel_originator.as_str());
        let telemetry =
            codex_rollout::sqlite_telemetry_recorder(metrics.clone(), otel_originator.as_str());
        let _ = codex_state::install_process_db_telemetry(telemetry);
    }
    let state_db = init_state_db_for_app_server_target(&config, &app_server_target).await?;
    let config_toml_log_dir_configured = config
        .config_layer_stack
        .effective_config()
        .as_table()
        .is_some_and(|table| table.contains_key("log_dir"));

    crate::markdown_render::preferences::init(config.tui_rendering);
    set_default_client_residency_requirement(config.enforce_residency.value());

    if let Some(warning) = add_dir_warning_message(
        &cli.add_dir,
        &config.permissions.effective_permission_profile(),
        config.cwd.as_path(),
    ) {
        #[allow(clippy::print_stderr)]
        {
            eprintln!("Error adding directories: {warning}");
            std::process::exit(1);
        }
    }

    if !app_server_target.uses_remote_workspace() {
        #[allow(clippy::print_stderr)]
        if let Err(err) = enforce_login_restrictions(&config.auth_config()).await {
            if let Some(prepared) = startup_worktree.as_ref() {
                return Err(std::io::Error::other(
                    prepared.retained_error(err).to_string(),
                ));
            }
            eprintln!("{err}");
            std::process::exit(1);
        }
    }

    let (tui_file_layer, _tui_file_log_guard) = if config_toml_log_dir_configured {
        let log_dir = config.log_dir.clone();
        std::fs::create_dir_all(&log_dir)?;
        let mut log_file_opts = OpenOptions::new();
        log_file_opts.create(true).append(true);

        // Ensure the file is only readable and writable by the current user.
        // Doing the equivalent to `chmod 600` on Windows is quite a bit more
        // code and requires the Windows API crates.
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            log_file_opts.mode(0o600);
        }

        let log_file = log_file_opts.open(log_dir.join(TUI_LOG_FILE_NAME))?;
        let (non_blocking, guard) = non_blocking(log_file);
        let env_filter = EnvFilter::try_from_default_env().unwrap_or_else(|_| {
            EnvFilter::new("codex_core=info,codex_tui=info,codex_rmcp_client=info")
        });
        let file_layer = tracing_subscriber::fmt::layer()
            .with_writer(non_blocking)
            .with_target(true)
            .with_ansi(false)
            .with_span_events(
                tracing_subscriber::fmt::format::FmtSpan::NEW
                    | tracing_subscriber::fmt::format::FmtSpan::CLOSE,
            )
            .with_filter(env_filter);
        (Some(file_layer), Some(guard))
    } else {
        (None, None)
    };

    let feedback = codex_feedback::CodexFeedback::new();
    let feedback_layer = feedback.logger_layer();
    let feedback_metadata_layer = feedback.metadata_layer();

    if cli.oss && model_provider_override.is_some() {
        // We're in the oss section, so provider_id should be Some
        // Let's handle None case gracefully though just in case
        let provider_id = match model_provider_override.as_ref() {
            Some(id) => id,
            None => {
                error!("OSS provider unexpectedly not set when oss flag is used");
                return Err(std::io::Error::other(
                    "OSS provider not set but oss flag was used",
                ));
            }
        };
        ensure_oss_provider_ready(
            provider_id,
            config.model_providers.get(provider_id),
            config.model.as_deref(),
            config.http_client_factory(),
        )
        .await?;
    }

    let otel_logger_layer = otel.as_ref().and_then(|o| o.logger_layer());

    let otel_tracing_layer = otel.as_ref().and_then(|o| o.tracing_layer());

    let log_db = state_db
        .clone()
        .map(|state_db| log_db::start(state_db, Arc::new(feedback.clone())));
    let log_db_layer = log_db
        .clone()
        .map(|layer| layer.with_filter(log_db::default_filter()));

    let _ = tracing_subscriber::registry()
        .with(tui_file_layer)
        .with(feedback_layer)
        .with(feedback_metadata_layer)
        .with(log_db_layer)
        .with(otel_logger_layer)
        .with(otel_tracing_layer)
        .try_init();

    run_ratatui_app(
        cli,
        arg0_paths,
        loader_overrides,
        strict_config,
        app_server_target,
        remote_cwd_override,
        config,
        manually_selected_oss_provider,
        overrides,
        cli_kv_overrides,
        cloud_config_bundle,
        feedback,
        log_db,
        state_db,
        environment_manager,
        embedded_network_policy,
        daemon_startup_warning,
        startup_worktree,
    )
    .await
    .map_err(|err| std::io::Error::other(err.to_string()))
}
