//! Fullscreen lifecycle and event-loop orchestration for the app shell.
//!
//! [`run`] opens the launch session, builds the shell, and multiplexes terminal input, backend
//! events, and periodic work until something ends the app. The submodules own what each step
//! decides: `launch` opens and configures the first session, `terminal_events` applies terminal
//! input, `timers` sets the polling cadence, `animation` picks the visible animations,
//! `terminal_size` reports size telemetry, and `shutdown` closes every session.

mod animation;
mod launch;
mod shutdown;
mod terminal_events;
mod terminal_size;
mod timers;

use super::ResumeCwdRuntime;
use super::ShellClientConfig;
use super::ShellState;
use super::backend::AppShellBackend;
use super::backend_actions::TurnSubmission;
use super::local_app_theme;
use super::render::draw_shell;
use super::shell_layout::terminal_size_supported;
use super::startup_model_migration;
use crate::app_exit::AppExitInfo;
use crate::app_exit::ExitReason;
use crate::app_server_session::AppServerSession;
use crate::app_server_session::AppServerStartedThread;
use crate::app_server_session::writer_handoff;
use crate::harness::Harness;
use crate::legacy_core::config::Config;
use crate::resume_picker::SessionSelection;
use crate::token_usage::TokenUsage;
use crate::tui;
use crate::workspace_command::AppServerWorkspaceCommandRunner;
use animation::AnimationDemand;
use color_eyre::Result;
use color_eyre::eyre::WrapErr;
pub(super) use launch::start_selected_session;
use std::ops::ControlFlow;
use std::sync::Arc;
use std::time::Duration;
use terminal_size::TerminalSizeObserver;
use timers::EventLoopTimers;
use tokio::select;
use tokio_stream::StreamExt;

const APP_SERVER_FRAME_INTERVAL: Duration = Duration::from_millis(33);

/// Runs the fullscreen app from session launch until it exits, and describes the exit.
///
/// # Errors
///
/// Returns an error if the launch session cannot open, the key bindings are invalid, or the
/// terminal fails.
#[allow(clippy::too_many_arguments)]
pub(crate) async fn run(
    tui: &mut tui::Tui,
    mut app_server: AppServerSession,
    mut config: Config,
    resume_cwd_runtime: ResumeCwdRuntime,
    initial_prompt: Option<String>,
    initial_images: Vec<std::path::PathBuf>,
    initial_permissions: Option<Box<Config>>,
    session_selection: SessionSelection,
    startup_harness: Harness,
    startup_bootstrap: Option<crate::app_server_session::AppServerBootstrap>,
    worktree_runtime: crate::managed_worktree::WorktreeRuntime,
) -> Result<AppExitInfo> {
    tui.enter_alt_screen()
        .wrap_err("failed to enter fullscreen app shell")?;
    tui.frame_requester().schedule_frame();

    let bootstrap = match startup_bootstrap {
        Some(bootstrap) => bootstrap,
        None => app_server.bootstrap(&config).await?,
    };
    // Codex model migrations do not concern a launch that opens Claude Code.
    if startup_harness == Harness::Codex
        && startup_model_migration::run_model_migration_onboarding(
            tui,
            &mut app_server,
            &mut config,
            bootstrap.default_model.as_str(),
            &bootstrap.available_models,
        )
        .await?
        .is_exit()
    {
        app_server
            .shutdown()
            .await
            .inspect_err(|err| {
                tracing::warn!("app-server shutdown failed: {err}");
            })
            .ok();
        return Ok(canceled_launch());
    }

    let fallback_model = config
        .model
        .clone()
        .unwrap_or_else(|| bootstrap.default_model.clone());
    let workspace_command_runner = Arc::new(AppServerWorkspaceCommandRunner::new(
        app_server.request_handle(),
    ));

    let restoring_session = matches!(
        session_selection,
        SessionSelection::Resume(_) | SessionSelection::Fork(_)
    );
    let mut writer_wait = app_server.writer_handoff.subscribe();
    // From here on, sessions may run on Codex or Claude Code.
    let project_library = super::project_library::Library::open(&app_server, &config).await;
    let fork_parent = match &session_selection {
        SessionSelection::Fork(target) => Some(target.thread_id),
        _ => None,
    };
    let mut app_server = super::harness_backend::HarnessBackend::new(app_server, &config);
    if startup_harness == Harness::ClaudeCode
        && let SessionSelection::Resume(target) | SessionSelection::Fork(target) =
            &session_selection
    {
        app_server.remember_claude_session(target.thread_id);
    }
    let mut tui_events = tui.event_stream();
    let start_result = {
        let mut launch_config = config.clone();
        if let Some(scoped) = initial_permissions {
            launch_config.permissions = scoped.permissions;
            launch_config.approvals_reviewer = scoped.approvals_reviewer;
            launch_config.workspace_roots = scoped.workspace_roots;
        }
        let start = start_selected_session(
            &mut app_server,
            &launch_config,
            session_selection,
            startup_harness,
        );
        launch::show_loading_until_started(
            tui,
            &mut tui_events,
            &mut writer_wait,
            config.animations,
            start,
        )
        .await
    };
    let started = match start_result {
        Err(error) if error.is::<writer_handoff::Canceled>() => {
            app_server.shutdown().await?;
            return Ok(canceled_launch());
        }
        result => result?,
    };
    if let Some(worktree) = &worktree_runtime.startup {
        worktree.bind(started.session.thread_id)?;
    }
    let AppServerStartedThread {
        session,
        thread_status,
        turns,
        timeline,
        agent_threads,
        agent_history_task,
    } = started;
    let client_config_path = local_app_theme::selected_config_path(&config);
    let mut shell = ShellState::new(
        session,
        fallback_model,
        bootstrap.available_models,
        ShellClientConfig {
            codex_home: config.codex_home.to_path_buf(),
            config_path: client_config_path,
            app_theme: crate::app_theme::configured(&config),
            tui_theme: config.tui_theme.clone(),
            shimmer_enabled: config.tui_effects.shimmer,
            animations: config.animations,
            show_tooltips: config.show_tooltips,
        },
        resume_cwd_runtime,
    );
    match project_library {
        Ok(library) => shell.projects.library = Some(library),
        Err(err) => {
            shell.projects.load_error = Some(format!("Project catalog unavailable · {err}"))
        }
    }
    if let Some(parent) = fork_parent
        && !shell.ephemeral
    {
        shell
            .inherit_project(parent, shell.thread_id, shell.harness())
            .await;
    }
    if !restoring_session {
        shell.show_new_session(None);
    }
    if restoring_session || shell.model_provider_id != config.model_provider_id {
        shell.refresh_session_models(&app_server);
    }
    let mut permission_defaults = super::permission_modes::WorkspacePermissionDefaults::default();
    launch::configure_shell(&mut shell, tui, &config)?;
    shell.worktree_loader = Some(worktree_runtime.loader.clone());
    shell.workspace_command_runner = Some(workspace_command_runner.clone());
    shell.restore_thread_lifecycle(thread_status, &turns);
    shell.ingest_thread_history(turns, timeline);
    shell.install_agent_history(agent_threads, agent_history_task);
    let mut session_list = std::mem::take(&mut shell.session_list);
    session_list.remember_open(&shell);
    shell.session_list = session_list;
    for error in tui.take_startup_errors() {
        shell.push_error(error);
    }
    // Paint the restored conversation and start accepting input before secondary dashboard data
    // completes. These lookups can cross a remote app-server boundary, so their results are
    // revision-guarded and applied from the event loop as they become available.
    shell.attach_media_paths(initial_images).await?;
    let mut pending_initial_prompt = initial_prompt
        .filter(|prompt| !prompt.trim().is_empty())
        .or_else(|| shell.composer.has_attachments().then(String::new));
    let has_initial_prompt = pending_initial_prompt.is_some();
    let mut size_observer = TerminalSizeObserver::new(
        terminal_size::launch_tags(&config, &app_server),
        tui.terminal.size()?,
    );
    draw_shell(tui, &shell)?;
    shell.start_initial_dashboard_hydration(&app_server);
    shell.request_queue_hydration(&app_server);
    if !has_initial_prompt {
        shell.start_initial_goal_hydration(&app_server);
    }

    let run_result: Result<ExitReason> = async {
        let mut timers = EventLoopTimers::start();
        let mut stored_sessions_revision = app_server.claude_host().map(|host| host.stored_sessions_revision());
        let exit_reason = loop {
            if permission_defaults.refresh(&mut shell, &config, &worktree_runtime.loader, app_server.codex()).await {
                tui.frame_requester().schedule_frame();
            }
            let terminal_size = tui.terminal.size()?;
            let show_shell = terminal_size_supported(terminal_size.width, terminal_size.height);
            let animations = AnimationDemand::of(&shell, show_shell, tui.is_focused());
            shell.refresh_status_metadata(&app_server);
            if shell.poll_bridged_state(&app_server) {
                tui.frame_requester().schedule_frame();
            }
            shell.poll_automatic_recap(tui.is_focused(), &config, &app_server);

            size_observer.observe(&config, terminal_size, shell.thread_id, shell.active_turn_id.as_deref());
            if show_shell && let Some(prompt) = pending_initial_prompt.take() {
                shell.start_turn(&app_server, prompt, TurnSubmission::Initial);
                tui.frame_requester().schedule_frame();
            }
            let user_input_auto_resolution_deadline = shell.next_input_deadline();
            select! {
                _ = writer_wait.changed() => {
                    shell.waiting_for_writer = writer_wait.borrow().is_some();
                    tui.frame_requester().schedule_frame();
                }
                _ = timers.automatic_recap.tick() => {},
                event = tui_events.next() => {
                    let Some(event) = event else {
                        break ExitReason::UserRequested;
                    };
                    let flow = terminal_events::handle_terminal_event(
                        tui, &mut shell, &mut app_server, &config, &writer_wait, event,
                    ).await?;
                    if let ControlFlow::Break(reason) = flow {
                        break reason;
                    }
                }
                event = app_server.next_event() => {
                    match event {
                        Some(event) => {
                            match shell.handle_app_server_event(&mut app_server, event).await {
                                Ok(false) => {}
                                Ok(true) => tui.frame_requester().schedule_frame_in(APP_SERVER_FRAME_INTERVAL),
                                Err(err) => {
                                    shell.report_action_error("failed to handle app-server event", err);
                                    tui.frame_requester().schedule_frame();
                                }
                            }
                        }
                        None => {
                            break app_server_disconnected(&mut shell);
                        }
                    }
                }
                _ = timers.agent_history.tick(), if shell.agent_panel.is_some() || shell.has_view_work() || shell.hidden_sessions().any(ShellState::has_view_work) => {
                    for session in shell.hidden_sessions_mut().filter(|s| s.has_view_work()) {
                        session.poll_session_views(&app_server).await;
                    }
                    let changed = shell.poll_agent_panel(&app_server).await;
                    if shell.poll_session_views(&app_server).await || changed {
                        tui.frame_requester().schedule_frame();
                    }
                }
                _ = timers.backend_actions.tick(), if shell.has_action_work() || shell.hidden_sessions().any(ShellState::has_action_work) || shell.pending_worktree.is_some() || shell.pets.has_work() => {
                    let mut changed = shell.poll_pets().await;
                    changed |= shell.poll_managed_worktree(&mut config, &app_server).await;
                    for session in shell.hidden_sessions_mut().filter(|s| s.has_action_work()) {
                        let was_working = session.session_working();
                        session.poll_session_actions(&mut app_server, super::session_events::Visibility::Background).await;
                        changed |= was_working != session.session_working();
                    }
                    changed |= shell.poll_session_actions(&mut app_server, super::session_events::Visibility::Foreground).await;
                    if changed {
                        tui.frame_requester().schedule_frame();
                    }
                }
                _ = timers.projects.tick(), if shell.dashboard_visible && shell.dashboard_route == super::DashboardRoute::Sessions && shell.projects.task.is_none() => {
                    let revision = app_server.claude_host().map(|host| host.stored_sessions_revision());
                    if revision != stored_sessions_revision {
                        stored_sessions_revision = revision;
                        shell.invalidate_session_list_refresh();
                        shell.start_session_list_refresh(&app_server);
                    } else {
                        shell.poll_project_catalog(&app_server);
                    }
                }
                _ = timers.rate_limits.tick() => {
                    for session in shell.hidden_sessions_mut() {
                        if session.active_goal.as_ref().is_some_and(|goal|
                            goal.status == codex_app_server_protocol::ThreadGoalStatus::UsageLimited) {
                            session.request_rate_limits_refresh();
                        }
                    }
                    shell.request_rate_limits_refresh();
                    shell.request_thread_usage_refresh();
                }
                _ = timers.workspace_status.tick() => {
                    shell.poll_workspace_status_if_visible();
                }
                _ = tokio::time::sleep_until(
                    user_input_auto_resolution_deadline
                        .unwrap_or_else(tokio::time::Instant::now)
                ), if user_input_auto_resolution_deadline.is_some() => {
                    if shell.resolve_due_inputs(&app_server) {
                        tui.frame_requester().schedule_frame();
                    }
                }
                _ = timers.effects.tick(), if animations.has_effects() => {
                    animations.advance_effects(&mut shell);
                    tui.frame_requester().schedule_frame();
                }
                _ = timers.status_spinner.tick(), if animations.status || size_observer.is_settling() => {
                    size_observer.settle(&config, || tui.terminal.size())?;
                    if animations.status {
                        shell.chrome_animation_frame = shell.chrome_animation_frame.wrapping_add(1);
                        tui.frame_requester().schedule_frame();
                    }
                }
                _ = timers.turn_timer.tick(), if show_shell && shell.turn_started_at.is_some() => {
                    tui.frame_requester().schedule_frame();
                }
            }
        };
        Ok(exit_reason)
    }
    .await;

    shutdown::close_shell(&mut shell, app_server, run_result).await
}

/// The exit for a launch the user canceled before a session opened.
fn canceled_launch() -> AppExitInfo {
    AppExitInfo {
        token_usage: TokenUsage::default(),
        thread_id: None,
        resume_hint: None,
        update_action: None,
        exit_reason: ExitReason::UserRequested,
    }
}

/// Notes a lost app-server in the transcript and returns the exit it causes.
fn app_server_disconnected(shell: &mut ShellState) -> ExitReason {
    shell.push_system("app-server disconnected");
    ExitReason::Fatal("app-server disconnected".to_string())
}
