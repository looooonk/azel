//! Closes every open session and the backend when the shell exits.

use crate::app_exit::AppExitInfo;
use crate::app_exit::ExitReason;
use crate::app_shell::ShellState;
use crate::app_shell::backend::AppShellBackend;
use crate::app_shell::backend::SessionBackend;
use crate::app_shell::backend::shutdown_app_shell_backend;
use crate::app_shell::harness_backend::HarnessBackend;
use crate::harness::Harness;
use color_eyre::Result;
use std::collections::HashSet;

/// Releases what the shell's sessions hold, stops the backend, and describes the exit.
///
/// Cleanup runs in full even when the event loop failed.
///
/// # Errors
///
/// Returns the event loop's error, or the error from removing a pet image from the terminal.
pub(super) async fn close_shell(
    shell: &mut ShellState,
    mut app_server: HarnessBackend,
    run_result: Result<ExitReason>,
) -> Result<AppExitInfo> {
    let pet_clear_result = shell.pets.clear();
    let resume_target = shell.side_parent.as_deref().unwrap_or(&*shell);
    let resume_id = resume_target.thread_id;
    let resume_hint = resume_target.resume_hint();
    let resume_harness = resume_target.harness();
    let claude_resume = (resume_harness == Harness::ClaudeCode)
        .then(|| app_server.claude_host())
        .flatten();
    let mut subscriptions = HashSet::new();
    let mut parked = std::mem::take(&mut shell.background_sessions);
    let mut parent = shell.side_parent.take();
    for session in parked
        .values_mut()
        .map(Box::as_mut)
        .chain(parent.as_deref_mut())
        .chain(std::iter::once(&mut *shell))
    {
        session.cancel_shell_command();
        session.close_agent_views();
        session.close_tool_output();
        session.close_diff_view();
        session.close_account_auth(&mut app_server).await;
        session.cancel_agent_history().await;
        subscriptions.extend(session.tracked_thread_ids());
        session.cancel_session_hydration();
        session.finish_subscription_cleanup().await;
    }
    app_server
        .unsubscribe_threads(subscriptions.into_iter().collect())
        .await;
    shutdown_app_shell_backend(app_server)
        .await
        .inspect_err(|err| {
            tracing::warn!("app-server shutdown failed: {err}");
        })
        .ok();
    let exit_reason = run_result?;
    pet_clear_result?;

    // Shutdown waits for Claude's final transcript write. A fresh chat or
    // unused fork may still have no saved session.
    let saved = match resume_harness {
        Harness::Codex => true,
        Harness::ClaudeCode => {
            claude_resume.is_none_or(|host| host.has_saved_session(&resume_id.to_string()))
        }
        // `azel resume` cannot open Antigravity conversations; the session
        // list in either interface can.
        Harness::Antigravity => false,
    };
    Ok(AppExitInfo {
        token_usage: shell.token_usage.clone(),
        thread_id: saved.then_some(resume_id),
        resume_hint: resume_hint.filter(|_| saved),
        update_action: shell.pending_update_action,
        exit_reason,
    })
}
