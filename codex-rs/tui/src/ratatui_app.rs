//! Runs the full-screen application and restores the terminal afterwards.

use super::AppServerTarget;
use super::LoginStatus;
use super::TUI_CLIENT_NAME;
use super::app_exit::AppExitInfo;
use super::app_exit::ExitReason;
use super::app_server_session::AppServerSession;
use super::app_shell;
use super::cli::Cli;
use super::config_update;
use super::get_login_status;
use super::latest_session_cwd_filter;
use super::load_config_or_exit;
use super::load_config_or_exit_with_fallback_cwd;
use super::lookup_latest_session_target_with_app_server;
use super::lookup_session_target_with_app_server;
use super::managed_worktree;
use super::resolve_startup_resume_or_fork_cwd;
use super::resume_lookup::ClaudeSessions;
use super::resume_picker;
use super::session_log;
use super::should_show_login_screen;
use super::should_show_trust_screen;
use super::shutdown_app_server_if_present;
use super::start_app_server;
use super::tui;
use super::uses_remote_workspace_or_environment;
use crate::harness::Harness;
use crate::legacy_core::config::Config;
use crate::legacy_core::config::ConfigOverrides;
use crate::session_resume::ResolveCwdOutcome;
use crate::startup_hooks_review::StartupHooksReviewOutcome;
use crate::startup_hooks_review::load_startup_hooks_review_entry;
use crate::startup_hooks_review::maybe_run_startup_hooks_review;
use crate::tui::Tui;
use codex_arg0::Arg0DispatchPaths;
use codex_cloud_config::chatgpt_config_bundle_loader_for_storage;
use codex_config::CloudConfigBundleLoader;
use codex_config::LoaderOverrides;
use codex_exec_server::EnvironmentManager;
use codex_login::default_client::set_default_client_residency_requirement;
use codex_protocol::config_types::AltScreenMode;
use codex_rollout::StateDbHandle;
use codex_state::log_db;
use codex_utils_absolute_path::AbsolutePathBuf;
use codex_utils_home_dir::find_codex_home;
use std::path::PathBuf;
use std::sync::Arc;
use tracing::error;
use tracing::warn;

#[allow(clippy::too_many_arguments)]
pub(super) async fn run_ratatui_app(
    cli: Cli,
    arg0_paths: Arg0DispatchPaths,
    loader_overrides: LoaderOverrides,
    strict_config: bool,
    app_server_target: AppServerTarget,
    remote_cwd_override: Option<PathBuf>,
    initial_config: Config,
    manually_selected_oss_provider: Option<String>,
    overrides: ConfigOverrides,
    cli_kv_overrides: Vec<(String, toml::Value)>,
    mut cloud_config_bundle: CloudConfigBundleLoader,
    feedback: codex_feedback::CodexFeedback,
    log_db: Option<log_db::LogDbLayer>,
    state_db: Option<StateDbHandle>,
    environment_manager: Arc<EnvironmentManager>,
    embedded_network_policy: codex_app_server_client::EmbeddedNetworkPolicy,
    daemon_startup_warning: Option<String>,
    mut startup_worktree: Option<managed_worktree::PreparedWorktree>,
) -> color_eyre::Result<AppExitInfo> {
    let uses_remote_workspace = app_server_target.uses_remote_workspace();
    let startup_model_provider = initial_config.model_provider_id.clone();
    color_eyre::install()?;

    install_terminal_restoring_panic_hook(restore);
    let mut initialized_terminal = tui::init()?;
    let mut terminal_restore_guard = TerminalRestoreGuard::new();
    initialized_terminal.terminal.clear()?;

    let mut tui = Tui::new(
        initialized_terminal.terminal,
        initialized_terminal.enhanced_keys_supported,
        initialized_terminal.equation_protocol,
        initialized_terminal.stderr_guard,
    );
    if let Some(warning) = daemon_startup_warning {
        tui.push_startup_error(warning);
    }
    let startup_uses_alt_screen =
        determine_alt_screen_mode(cli.no_alt_screen, initial_config.tui_alternate_screen);
    tui.set_alt_screen_enabled(startup_uses_alt_screen);

    #[cfg(not(debug_assertions))]
    {
        use crate::update_prompt::UpdatePromptOutcome;

        let skip_update_prompt = cli.prompt.as_ref().is_some_and(|prompt| !prompt.is_empty());
        if !skip_update_prompt {
            match crate::update_prompt::run_update_prompt_if_needed(&mut tui, &initial_config)
                .await?
            {
                UpdatePromptOutcome::Continue => {}
                UpdatePromptOutcome::RunUpdate(action) => {
                    terminal_restore_guard.restore()?;
                    return Ok(AppExitInfo {
                        token_usage: crate::token_usage::TokenUsage::default(),
                        thread_id: None,
                        resume_hint: None,
                        update_action: Some(action),
                        exit_reason: ExitReason::UserRequested,
                    });
                }
            }
        }
    }

    // Initialize high-fidelity session event logging if enabled.
    session_log::maybe_init(&initial_config);

    let app_server_session = match start_app_server(
        TUI_CLIENT_NAME,
        &app_server_target,
        arg0_paths.clone(),
        initial_config.clone(),
        cli_kv_overrides.clone(),
        loader_overrides.clone(),
        strict_config,
        cloud_config_bundle.clone(),
        feedback.clone(),
        log_db.clone(),
        state_db.clone(),
        environment_manager.clone(),
        embedded_network_policy.clone(),
    )
    .await
    {
        Ok(app_server) => AppServerSession::new(app_server, app_server_target.thread_params_mode()),
        Err(err) => {
            terminal_restore_guard.restore_silently();
            session_log::log_session_end();
            return Err(err);
        }
    }
    .with_cloud_environment(cli.cloud.environment.clone())
    .with_remote_cwd_override(remote_cwd_override.clone())
    .with_launch_overrides(&overrides);
    if let Some(provider) = manually_selected_oss_provider.as_deref()
        && let Err(err) = config_update::write_config_batch(
            app_server_session.request_handle(),
            vec![config_update::build_oss_provider_edit(provider)],
        )
        .await
    {
        warn!(
            %err,
            provider,
            "Failed to persist selected OSS provider preference"
        );
    }
    let mut app_server = Some(app_server_session);

    let should_show_trust_screen_flag =
        !uses_remote_workspace && should_show_trust_screen(&initial_config);
    let login_status = if initial_config.model_provider.requires_openai_auth {
        let Some(app_server) = app_server.as_mut() else {
            unreachable!("app server should exist when auth is required");
        };
        get_login_status(app_server, &initial_config).await?
    } else {
        LoginStatus::NotAuthenticated
    };
    let show_login_screen = should_show_login_screen(login_status, &initial_config);

    // Signed out of Codex, the user can run this launch on Claude Code alone.
    let mut claude_only = false;
    let mut config = if show_login_screen {
        let Some(startup_app_server) = app_server.as_mut() else {
            unreachable!("app server should be initialized for startup login flow");
        };
        match app_shell::run_login_onboarding(
            &mut tui,
            startup_app_server,
            &initial_config,
            login_status,
            &app_server_target,
        )
        .await?
        {
            app_shell::LoginOnboardingOutcome::Continue => {}
            app_shell::LoginOnboardingOutcome::StartClaude => claude_only = true,
            app_shell::LoginOnboardingOutcome::Exit => {
                shutdown_app_server_if_present(app_server.take()).await;
                terminal_restore_guard.restore_silently();
                session_log::log_session_end();
                let _ = tui.terminal.clear();
                return Ok(AppExitInfo {
                    token_usage: crate::token_usage::TokenUsage::default(),
                    thread_id: None,
                    resume_hint: None,
                    update_action: None,
                    exit_reason: ExitReason::UserRequested,
                });
            }
        }
        if claude_only || uses_remote_workspace {
            // Codex's sign-in did not change here, so its cloud policy and the
            // config loaded from it still stand.
            initial_config
        } else {
            // If this onboarding run included the login step, always refresh the cloud config
            // bundle and rebuild config. This avoids missing newly available cloud-managed policy
            // due to login status detection edge cases.
            cloud_config_bundle = chatgpt_config_bundle_loader_for_storage(
                initial_config.auth_config(),
                /*enable_codex_api_key_env*/ false,
            )
            .await?;

            // Reload config so current process state reflects persisted auth changes.
            load_config_or_exit(
                cli_kv_overrides.clone(),
                overrides.clone(),
                loader_overrides.clone(),
                cloud_config_bundle.clone(),
                strict_config,
            )
            .await
        }
    } else {
        initial_config
    };

    if should_show_trust_screen_flag {
        let Some(startup_app_server) = app_server.as_mut() else {
            unreachable!("app server should be initialized for startup trust flow");
        };
        match app_shell::run_startup_onboarding(&mut tui, startup_app_server, &config).await? {
            app_shell::StartupOnboardingOutcome::Continue { trust_persisted } => {
                if trust_persisted {
                    config = load_config_or_exit(
                        cli_kv_overrides.clone(),
                        overrides.clone(),
                        loader_overrides.clone(),
                        cloud_config_bundle.clone(),
                        strict_config,
                    )
                    .await;
                }
            }
            app_shell::StartupOnboardingOutcome::Exit => {
                shutdown_app_server_if_present(app_server.take()).await;
                terminal_restore_guard.restore_silently();
                session_log::log_session_end();
                let _ = tui.terminal.clear();
                return Ok(AppExitInfo {
                    token_usage: crate::token_usage::TokenUsage::default(),
                    thread_id: None,
                    resume_hint: None,
                    update_action: None,
                    exit_reason: ExitReason::UserRequested,
                });
            }
        }
    }

    let mut missing_session_exit = |id_str: &str, action: &str| {
        error!("Error finding conversation path: {id_str}");
        terminal_restore_guard.restore_silently();
        session_log::log_session_end();
        let _ = tui.terminal.clear();
        Ok(AppExitInfo {
            token_usage: crate::token_usage::TokenUsage::default(),
            thread_id: None,
            resume_hint: None,
            update_action: None,
            exit_reason: ExitReason::Fatal(format!(
                "No saved session found with ID {id_str}. Run `azel {action}` without an ID to choose from existing sessions."
            )),
        })
    };

    let use_fork = cli.fork_picker || cli.fork_last || cli.fork_session_id.is_some();
    // Claude Code keeps its sessions on this machine, where Codex's app-server
    // cannot see them.
    let find_claude_session =
        async |id_or_name: &str| -> color_eyre::Result<Option<resume_picker::SessionTarget>> {
            if uses_remote_workspace {
                return Ok(None);
            }
            ClaudeSessions::open(&config).find(id_or_name).await
        };
    let mut stored_session_harness = Harness::Codex;
    let session_selection = if use_fork {
        if let Some(id_str) = cli.fork_session_id.as_deref() {
            let Some(startup_app_server) = app_server.as_mut() else {
                unreachable!("app server should be initialized for --fork <id>");
            };
            match lookup_session_target_with_app_server(startup_app_server, id_str).await? {
                Some(target_session) => resume_picker::SessionSelection::Fork(target_session),
                None => match find_claude_session(id_str).await? {
                    Some(target_session) => {
                        stored_session_harness = Harness::ClaudeCode;
                        resume_picker::SessionSelection::Fork(target_session)
                    }
                    None => {
                        shutdown_app_server_if_present(app_server.take()).await;
                        return missing_session_exit(id_str, "fork");
                    }
                },
            }
        } else if cli.fork_last {
            let filter_cwd = latest_session_cwd_filter(
                uses_remote_workspace,
                remote_cwd_override.as_deref(),
                &config,
                cli.fork_show_all,
            );
            let latest = if claude_only {
                stored_session_harness = Harness::ClaudeCode;
                ClaudeSessions::open(&config).latest(filter_cwd).await?
            } else {
                let Some(app_server) = app_server.as_mut() else {
                    unreachable!("app server should be initialized for --fork --last");
                };
                lookup_latest_session_target_with_app_server(
                    resume_picker::SessionPickerAction::Fork,
                    app_server,
                    &config,
                    filter_cwd,
                    /*include_non_interactive*/ false,
                )
                .await?
            };
            match latest {
                Some(target_session) => resume_picker::SessionSelection::Fork(target_session),
                None => resume_picker::SessionSelection::StartFresh,
            }
        } else if cli.fork_picker {
            let selection = if claude_only {
                stored_session_harness = Harness::ClaudeCode;
                let Some(app_server) = app_server.as_ref() else {
                    unreachable!("app server should be initialized for --fork picker");
                };
                resume_picker::run_claude_session_picker(
                    &mut tui,
                    &config,
                    cli.fork_show_all,
                    resume_picker::SessionPickerAction::Fork,
                    ClaudeSessions::open(&config),
                    app_server.request_handle(),
                )
                .await?
            } else {
                let Some(app_server) = app_server.take() else {
                    unreachable!("app server should be initialized for --fork picker");
                };
                resume_picker::run_fork_picker_with_app_server(
                    &mut tui,
                    &config,
                    cli.fork_show_all,
                    app_server,
                )
                .await?
            };
            match selection {
                resume_picker::SessionSelection::Exit => {
                    // The Codex picker has already shut its app-server down.
                    shutdown_app_server_if_present(app_server.take()).await;
                    terminal_restore_guard.restore_silently();
                    session_log::log_session_end();
                    return Ok(AppExitInfo {
                        token_usage: crate::token_usage::TokenUsage::default(),
                        thread_id: None,
                        resume_hint: None,
                        update_action: None,
                        exit_reason: ExitReason::UserRequested,
                    });
                }
                other => other,
            }
        } else {
            resume_picker::SessionSelection::StartFresh
        }
    } else if let Some(id_str) = cli.resume_session_id.as_deref() {
        let Some(startup_app_server) = app_server.as_mut() else {
            unreachable!("app server should be initialized for --resume <id>");
        };
        match lookup_session_target_with_app_server(startup_app_server, id_str).await? {
            Some(target_session) => resume_picker::SessionSelection::Resume(target_session),
            None => match find_claude_session(id_str).await? {
                Some(target_session) => {
                    stored_session_harness = Harness::ClaudeCode;
                    resume_picker::SessionSelection::Resume(target_session)
                }
                None => {
                    shutdown_app_server_if_present(app_server.take()).await;
                    return missing_session_exit(id_str, "resume");
                }
            },
        }
    } else if cli.resume_last {
        let filter_cwd = latest_session_cwd_filter(
            uses_remote_workspace,
            remote_cwd_override.as_deref(),
            &config,
            cli.resume_show_all,
        );
        let latest = if claude_only {
            stored_session_harness = Harness::ClaudeCode;
            ClaudeSessions::open(&config).latest(filter_cwd).await?
        } else {
            let Some(app_server) = app_server.as_mut() else {
                unreachable!("app server should be initialized for --resume --last");
            };
            lookup_latest_session_target_with_app_server(
                resume_picker::SessionPickerAction::Resume,
                app_server,
                &config,
                filter_cwd,
                cli.resume_include_non_interactive,
            )
            .await?
        };
        match latest {
            Some(target_session) => resume_picker::SessionSelection::Resume(target_session),
            None => resume_picker::SessionSelection::StartFresh,
        }
    } else if cli.resume_picker {
        let selection = if claude_only {
            stored_session_harness = Harness::ClaudeCode;
            let Some(app_server) = app_server.as_ref() else {
                unreachable!("app server should be initialized for --resume picker");
            };
            resume_picker::run_claude_session_picker(
                &mut tui,
                &config,
                cli.resume_show_all,
                resume_picker::SessionPickerAction::Resume,
                ClaudeSessions::open(&config),
                app_server.request_handle(),
            )
            .await?
        } else {
            let Some(app_server) = app_server.take() else {
                unreachable!("app server should be initialized for --resume picker");
            };
            resume_picker::run_resume_picker_with_app_server(
                &mut tui,
                &config,
                cli.resume_show_all,
                cli.resume_include_non_interactive,
                app_server,
            )
            .await?
        };
        match selection {
            resume_picker::SessionSelection::Exit => {
                // The Codex picker has already shut its app-server down.
                shutdown_app_server_if_present(app_server.take()).await;
                terminal_restore_guard.restore_silently();
                session_log::log_session_end();
                return Ok(AppExitInfo {
                    token_usage: crate::token_usage::TokenUsage::default(),
                    thread_id: None,
                    resume_hint: None,
                    update_action: None,
                    exit_reason: ExitReason::UserRequested,
                });
            }
            other => other,
        }
    } else {
        resume_picker::SessionSelection::StartFresh
    };

    let current_cwd = config.cwd.clone();
    let resolved_cwd = if stored_session_harness == Harness::ClaudeCode {
        // Claude Code reopens a session in the directory it recorded for it.
        Ok(ResolveCwdOutcome::Continue(None))
    } else {
        resolve_startup_resume_or_fork_cwd(
            &mut tui,
            &config,
            state_db.as_deref(),
            &session_selection,
            cli.cwd.as_deref(),
            uses_remote_workspace,
            uses_remote_workspace_or_environment(&app_server_target, &environment_manager),
        )
        .await
    };
    let fallback_cwd = match resolved_cwd {
        Ok(ResolveCwdOutcome::Continue(cwd)) => cwd,
        Ok(ResolveCwdOutcome::Exit) => {
            terminal_restore_guard.restore_silently();
            session_log::log_session_end();
            return Ok(AppExitInfo {
                token_usage: crate::token_usage::TokenUsage::default(),
                thread_id: None,
                resume_hint: None,
                update_action: None,
                exit_reason: ExitReason::UserRequested,
            });
        }
        Err(err) => {
            terminal_restore_guard.restore_silently();
            session_log::log_session_end();
            return Err(err);
        }
    };

    let picker_cancelled_without_selection = matches!(
        session_selection,
        resume_picker::SessionSelection::StartFresh
    ) && (cli.resume_picker || cli.fork_picker);

    let mut config = match &session_selection {
        resume_picker::SessionSelection::Resume(_) | resume_picker::SessionSelection::Fork(_) => {
            load_config_or_exit_with_fallback_cwd(
                cli_kv_overrides.clone(),
                overrides.clone(),
                loader_overrides.clone(),
                cloud_config_bundle.clone(),
                strict_config,
                fallback_cwd,
            )
            .await
        }
        resume_picker::SessionSelection::StartFresh if picker_cancelled_without_selection => {
            load_config_or_exit(
                cli_kv_overrides.clone(),
                overrides.clone(),
                loader_overrides.clone(),
                cloud_config_bundle.clone(),
                strict_config,
            )
            .await
        }
        _ => config,
    };

    // Configure syntax highlighting theme from the final config — onboarding
    // and resume/fork can both reload config with a different tui_theme, so
    // this must happen after the last possible reload.
    if let Some(w) = crate::render::highlight::set_theme_override(
        config.tui_theme.clone(),
        find_codex_home().ok().map(AbsolutePathBuf::into_path_buf),
    ) {
        config.startup_warnings.push(w);
    }

    set_default_client_residency_requirement(config.enforce_residency.value());
    // Resolve the explicit approval preset under the selected workspace's constraints.
    // Later sessions keep the root invocation's permissions.
    let initial_permissions = if let Some(preset) = &cli.initial_approval_preset {
        if uses_remote_workspace
            && matches!(
                session_selection,
                resume_picker::SessionSelection::Resume(_)
            )
        {
            color_eyre::eyre::bail!(
                "Permission overrides are not supported when resuming a remote task."
            );
        }
        let mut scoped = overrides.clone();
        if preset.overrides_root_permissions {
            scoped.sandbox_mode = None;
            scoped.approval_policy = None;
        }
        let scoped_config = load_config_or_exit_with_fallback_cwd(
            preset
                .config
                .parse_overrides()
                .map_err(color_eyre::eyre::Report::msg)?,
            scoped,
            loader_overrides.clone(),
            cloud_config_bundle.clone(),
            strict_config,
            Some(config.cwd.to_path_buf()),
        )
        .await;
        Some(Box::new(scoped_config))
    } else {
        None
    };
    let explicit_cwd = cli.cwd.clone();
    let initial_images = cli.images.clone();
    let Cli {
        prompt,
        no_alt_screen,
        agents_overview,
        daemon_cli_executable,
        ..
    } = cli;

    let use_alt_screen = determine_alt_screen_mode(no_alt_screen, config.tui_alternate_screen);
    tui.set_alt_screen_enabled(use_alt_screen);
    if config.model_provider_id != startup_model_provider
        && matches!(&app_server_target, AppServerTarget::Embedded)
    {
        // Providers are fixed at app-server startup, including during onboarding.
        shutdown_app_server_if_present(app_server.take()).await;
    }
    let mut app_server = match app_server {
        Some(app_server) => app_server,
        None => match start_app_server(
            TUI_CLIENT_NAME,
            &app_server_target,
            arg0_paths,
            config.clone(),
            cli_kv_overrides.clone(),
            loader_overrides.clone(),
            strict_config,
            cloud_config_bundle.clone(),
            feedback.clone(),
            log_db.clone(),
            state_db.clone(),
            environment_manager.clone(),
            embedded_network_policy.clone(),
        )
        .await
        {
            Ok(app_server) => {
                AppServerSession::new(app_server, app_server_target.thread_params_mode())
                    .with_cloud_environment(cli.cloud.environment.clone())
                    .with_remote_cwd_override(remote_cwd_override.clone())
                    .with_launch_overrides(&overrides)
            }
            Err(err) => {
                terminal_restore_guard.restore_silently();
                session_log::log_session_end();
                return Err(err);
            }
        },
    };

    let worktree_loader = managed_worktree::WorktreeConfigLoader {
        cli_overrides: cli_kv_overrides.clone(),
        overrides: overrides.clone(),
        loader_overrides: loader_overrides.clone(),
        cloud_config_bundle: cloud_config_bundle.clone(),
        strict_config,
    };
    if let Some(prepared) = startup_worktree.as_mut() {
        prepared.config = config.clone();
    }

    // Persistent app-server resumes may attach to an already-running thread,
    // where resume config overrides are ignored.
    let is_persistent_resume = !matches!(&app_server_target, AppServerTarget::Embedded)
        && matches!(
            &session_selection,
            resume_picker::SessionSelection::Resume(_)
        );
    let bypass_hook_trust_for_startup_review = config.bypass_hook_trust && !is_persistent_resume;
    let hooks_request_handle = app_server.request_handle();
    let hooks_cwd = config.cwd.to_path_buf();
    let (startup_bootstrap, startup_hooks_entry) = tokio::join!(
        app_server.bootstrap(&config),
        load_startup_hooks_review_entry(hooks_request_handle, hooks_cwd),
    );
    let startup_bootstrap = Some(match startup_bootstrap {
        Ok(bootstrap) => bootstrap,
        Err(error) if claude_only => {
            tracing::debug!("Codex bootstrap unavailable during Claude startup: {error}");
            crate::app_server_session::AppServerBootstrap {
                default_model: crate::harness::CLAUDE_DEFAULT_MODEL.to_owned(),
                available_models: Vec::new(),
            }
        }
        Err(error) => return Err(error),
    });
    // Codex hooks never run in a Claude Code session, and hooks nobody reviewed
    // stay disabled, so a Claude-only launch does not stop for this.
    let _startup_hooks_browser = if claude_only {
        None
    } else {
        match maybe_run_startup_hooks_review(
            &mut app_server,
            &mut tui,
            &config,
            bypass_hook_trust_for_startup_review,
            startup_hooks_entry,
        )
        .await?
        {
            StartupHooksReviewOutcome::Continue => None,
            StartupHooksReviewOutcome::OpenHooksBrowser(data) => Some(data),
        }
    };
    let session_selection = if agents_overview {
        match app_shell::run_agents_overview(&mut tui, &mut app_server).await? {
            Some(selection) => selection,
            None => {
                shutdown_app_server_if_present(Some(app_server)).await;
                let _ = tui.leave_alt_screen();
                terminal_restore_guard.restore_silently();
                session_log::log_session_end();
                return Ok(AppExitInfo {
                    token_usage: crate::token_usage::TokenUsage::default(),
                    thread_id: None,
                    resume_hint: None,
                    update_action: None,
                    exit_reason: ExitReason::UserRequested,
                });
            }
        }
    } else {
        session_selection
    };
    // A stored session runs on the harness that owns it. A fresh one runs on
    // Claude Code only when the launch is Claude-only.
    let startup_harness = match &session_selection {
        resume_picker::SessionSelection::Resume(_) | resume_picker::SessionSelection::Fork(_) => {
            stored_session_harness
        }
        resume_picker::SessionSelection::StartFresh | resume_picker::SessionSelection::Exit => {
            if claude_only {
                Harness::ClaudeCode
            } else {
                Harness::Codex
            }
        }
    };
    let app_result = app_shell::run(
        &mut tui,
        app_server,
        config,
        app_shell::ResumeCwdRuntime {
            daemon_update_available: daemon_cli_executable.is_some()
                && matches!(app_server_target, AppServerTarget::LocalDaemon { .. }),
            launch_cwd: current_cwd.to_path_buf(),
            explicit_cwd,
            uses_remote_workspace_or_environment: uses_remote_workspace_or_environment(
                &app_server_target,
                &environment_manager,
            ),
        },
        prompt,
        initial_images,
        initial_permissions,
        session_selection,
        startup_harness,
        startup_bootstrap,
        managed_worktree::WorktreeRuntime {
            loader: worktree_loader,
            startup: startup_worktree,
        },
    )
    .await;

    let _ = tui.leave_alt_screen();
    terminal_restore_guard.restore_silently();
    // Mark the end of the recorded session.
    session_log::log_session_end();
    // ignore error when collecting usage – report underlying error instead
    app_result
}

#[expect(
    clippy::print_stderr,
    reason = "TUI should no longer be displayed, so we can write to stderr."
)]
pub(super) fn restore() {
    if let Err(err) = tui::restore_after_exit() {
        eprintln!(
            "failed to restore terminal. Run `reset` or restart your terminal to recover: {err}"
        );
    }
}

pub(super) fn install_terminal_restoring_panic_hook(
    restore_terminal: impl Fn() + Send + Sync + 'static,
) {
    // Forward panic reports through tracing so they appear in the UI status
    // line, but do not swallow the default/color-eyre panic handler.
    // Chain to the previous hook so users still get a rich panic report
    // (including backtraces) after we restore the terminal.
    let prev_hook = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        tracing::error!("panic: {info}");
        restore_terminal();
        prev_hook(info);
    }));
}

pub(super) struct TerminalRestoreGuard {
    active: bool,
}

impl TerminalRestoreGuard {
    pub(super) fn new() -> Self {
        Self { active: true }
    }

    #[cfg_attr(debug_assertions, allow(dead_code))]
    pub(super) fn restore(&mut self) -> color_eyre::Result<()> {
        if self.active {
            crate::tui::restore_after_exit()?;
            self.active = false;
        }
        Ok(())
    }

    pub(super) fn restore_silently(&mut self) {
        if self.active {
            restore();
            self.active = false;
        }
    }
}

impl Drop for TerminalRestoreGuard {
    fn drop(&mut self) {
        self.restore_silently();
    }
}

/// Determine whether to use the terminal's alternate screen buffer.
///
/// - If `--no-alt-screen` is explicitly passed, always disable alternate screen
/// - Otherwise, respect the `tui.alternate_screen` config setting:
///   - `always`: Use alternate screen
///   - `never`: Inline mode only, preserves scrollback
///   - `auto` (default): Use alternate screen
pub(super) fn determine_alt_screen_mode(
    no_alt_screen: bool,
    tui_alternate_screen: AltScreenMode,
) -> bool {
    if no_alt_screen {
        return false;
    }

    tui_alternate_screen != AltScreenMode::Never
}
