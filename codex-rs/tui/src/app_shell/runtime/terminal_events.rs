//! Terminal input and redraw handling for the shell event loop.

use super::launch::WriterWait;
use super::launch::cancels_handoff;
use crate::app_exit::ExitReason;
use crate::app_shell::LocalSlashCommandOutcome;
use crate::app_shell::ShellState;
use crate::app_shell::harness_backend::HarnessBackend;
use crate::app_shell::render::draw_shell;
use crate::app_shell::shell_layout::terminal_size_supported;
use crate::app_shell::vim_input;
use crate::app_shell::vim_input::VimInputOutcome;
use crate::app_shell::vim_input::VimInputWaitOutcome;
use crate::legacy_core::config::Config;
use crate::tui::Tui;
use crate::tui::TuiEvent;
use color_eyre::Result;
use color_eyre::eyre::WrapErr;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyEventKind;
use crossterm::event::KeyModifiers;
use ratatui::layout::Position;
use ratatui::layout::Rect;
use std::ops::ControlFlow;

/// Applies one terminal event to the shell. Breaks when the event ends the app.
///
/// While the terminal is too small to show the shell, only resizes, redraws, and the keys that
/// cancel a chat switch or leave the size warning have an effect.
///
/// # Errors
///
/// Returns terminal errors and a failure to submit an answer written in an external editor. Other
/// failed actions are reported in the transcript instead.
pub(super) async fn handle_terminal_event(
    tui: &mut Tui,
    shell: &mut ShellState,
    app_server: &mut HarnessBackend,
    config: &Config,
    writer_wait: &WriterWait,
    event: TuiEvent,
) -> Result<ControlFlow<ExitReason>> {
    let size = tui.terminal.size()?;
    let area = Rect::from((Position::ORIGIN, size));
    let accepts_interaction = terminal_size_supported(size.width, size.height);
    match event {
        TuiEvent::Key(key) => {
            if cancels_handoff(key)
                && let Some(waiting) = writer_wait.borrow().as_ref()
            {
                waiting.cancel();
                return Ok(ControlFlow::Continue(()));
            }
            if accepts_interaction {
                return handle_key(tui, shell, app_server, config, area, key).await;
            }
            if leaves_size_warning(key) {
                return Ok(ControlFlow::Break(ExitReason::UserRequested));
            }
        }
        TuiEvent::Resize => {
            shell.cancel_dashboard_resize();
            shell.clear_text_selections();
            shell.clear_pointer_position();
            draw_shell(tui, shell)?;
            shell.fill_session_viewport(app_server);
        }
        TuiEvent::Draw => {
            draw_shell(tui, shell)?;
            shell.fill_session_viewport(app_server);
        }
        TuiEvent::MouseClick(_)
        | TuiEvent::MouseDrag(_)
        | TuiEvent::MouseRelease(_)
        | TuiEvent::MouseMove(_)
        | TuiEvent::MouseScroll { .. }
        | TuiEvent::Paste(_)
            if !accepts_interaction => {}
        TuiEvent::MouseClick(position) => {
            if let Err(err) = shell
                .handle_mouse_selection_down(area, position, config, app_server)
                .await
            {
                shell.report_action_error("action failed", err);
            }
            tui.frame_requester().schedule_frame();
        }
        TuiEvent::MouseDrag(position) => {
            shell.handle_mouse_selection_drag(area, position);
            tui.frame_requester().schedule_frame();
        }
        TuiEvent::MouseRelease(position) => {
            if let Err(err) = shell
                .handle_mouse_selection_release(area, position, config, app_server)
                .await
            {
                shell.report_action_error("action failed", err);
            }
            tui.frame_requester().schedule_frame();
        }
        TuiEvent::MouseMove(position) => {
            if shell.set_pointer_position(position) {
                tui.frame_requester().schedule_frame();
            }
        }
        TuiEvent::MouseScroll {
            position,
            direction,
        } => {
            if shell.handle_mouse_scroll(area, position, direction) {
                shell.start_session_list_next_page(app_server);
            }
            tui.frame_requester().schedule_frame();
        }
        TuiEvent::Paste(text) => {
            let edits_directory = shell
                .projects
                .settings
                .as_ref()
                .is_some_and(|settings| settings.editor().is_some());
            if edits_directory {
                shell.paste_directory(&text, app_server).await;
            } else if let Some(paths) = shell.insert_pasted_text(&text)
                && let Err(err) = shell.attach_media_paths(paths).await
            {
                shell.command_feedback("Attachment failed", err.to_string());
            }
            tui.frame_requester().schedule_frame();
        }
    }
    Ok(ControlFlow::Continue(()))
}

/// Whether `key` quits from the warning shown while the terminal is too small. Unlike
/// [`cancels_handoff`], Ctrl+C counts with other modifiers held.
fn leaves_size_warning(key: KeyEvent) -> bool {
    key.kind == KeyEventKind::Press
        && (key.code == KeyCode::Esc
            || key.code == KeyCode::Char('c') && key.modifiers.contains(KeyModifiers::CONTROL))
}

async fn handle_key(
    tui: &mut Tui,
    shell: &mut ShellState,
    app_server: &mut HarnessBackend,
    config: &Config,
    area: Rect,
    key: KeyEvent,
) -> Result<ControlFlow<ExitReason>> {
    if shell.handle_dashboard_resize_key(area, key) {
        tui.frame_requester().schedule_frame();
        return Ok(ControlFlow::Continue(()));
    }
    match shell
        .handle_key_in_area(area, key, config, app_server)
        .await
    {
        Ok(true) => return Ok(ControlFlow::Break(ExitReason::UserRequested)),
        Ok(false) => {}
        Err(err) => shell.report_action_error("action failed", err),
    }
    let flow = run_requested_editors(tui, shell, app_server, config).await?;
    if flow.is_continue() {
        tui.frame_requester().schedule_frame();
    }
    Ok(flow)
}

/// Runs the external editors the last key asked for, and applies each result where it belongs.
///
/// The app-server keeps being served while an editor owns the terminal.
async fn run_requested_editors(
    tui: &mut Tui,
    shell: &mut ShellState,
    app_server: &mut HarnessBackend,
    config: &Config,
) -> Result<ControlFlow<ExitReason>> {
    while let Some(request) = shell.take_vim_input_request() {
        let originating_thread_id = request.thread_id();
        let question = request.question.clone();
        let directory = request.directory;
        let replaced_draft = request.replaced_draft().map(str::to_string);
        draw_shell(tui, shell)?;
        shell.pets.clear()?;
        crate::terminal_title::clear_managed_terminal_title();
        let wait_outcome = tui
            .with_restored_terminal(|| {
                vim_input::wait_while_processing_events(shell, app_server, vim_input::run(request))
            })
            .await
            .wrap_err("failed to restore terminal around Vim input")?;
        let result = match wait_outcome {
            VimInputWaitOutcome::Completed(result) => result,
            VimInputWaitOutcome::AppServerDisconnected => {
                return Ok(ControlFlow::Break(super::app_server_disconnected(shell)));
            }
        };
        if directory {
            shell.complete_directory_editor(result, app_server).await;
            continue;
        }
        if let Some((source, position)) = question {
            shell
                .complete_question_editor(
                    originating_thread_id,
                    source,
                    position,
                    result,
                    app_server,
                )
                .await?;
            continue;
        }
        if originating_thread_id == shell.thread_id
            && replaced_draft.as_deref() == Some(shell.composer.submission_text().as_str())
            && matches!(
                &result,
                Ok(VimInputOutcome::Submit(_) | VimInputOutcome::ReturnDraft(_))
            )
        {
            shell.composer.clear_text();
        }
        match shell
            .complete_vim_input(originating_thread_id, result, config, app_server)
            .await
        {
            Ok(LocalSlashCommandOutcome::Continue) => {}
            Ok(LocalSlashCommandOutcome::Exit) => {
                return Ok(ControlFlow::Break(ExitReason::UserRequested));
            }
            Err(err) => shell.report_action_error("failed to submit Vim input", err),
        }
    }
    Ok(ControlFlow::Continue(()))
}

#[cfg(test)]
#[path = "terminal_events_tests.rs"]
mod tests;
