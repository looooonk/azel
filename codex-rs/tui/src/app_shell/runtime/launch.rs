//! Opens the session a launch starts with and applies the saved interface configuration to it.

use super::timers::STATUS_SPINNER_FRAME_INTERVAL;
use super::timers::ticking_now;
use crate::app_server_session::AppServerStartedThread;
use crate::app_server_session::writer_handoff;
use crate::app_shell::ShellState;
use crate::app_shell::backend::AppShellBackend;
use crate::app_shell::keybindings::ShellKeymap;
use crate::app_shell::start_logo;
use crate::equations::CellSize;
use crate::harness::Harness;
use crate::legacy_core::config::Config;
use crate::resume_picker::SessionSelection;
use crate::tui;
use crate::tui::TuiEvent;
use codex_app_server_protocol::ThreadStartSource;
use color_eyre::Result;
use color_eyre::eyre::eyre;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyEventKind;
use crossterm::event::KeyModifiers;
use std::future::Future;
use tokio::sync::watch;
use tokio_stream::Stream;
use tokio_stream::StreamExt;
use tokio_util::sync::CancellationToken;

/// Holds a token while a chat waits for another local session to release it. Canceling the token
/// gives up on that chat.
pub(super) type WriterWait = watch::Receiver<Option<CancellationToken>>;

/// Opens the session a launch starts with.
///
/// `harness` decides where a fresh session runs. A stored session runs on the
/// harness that owns it, which the backend already knows.
pub(in crate::app_shell) async fn start_selected_session<S>(
    app_server: &mut S,
    config: &Config,
    session_selection: SessionSelection,
    harness: Harness,
) -> Result<AppServerStartedThread>
where
    S: AppShellBackend,
{
    match session_selection {
        SessionSelection::StartFresh | SessionSelection::Exit => {
            let provider = harness.provider_id();
            app_server
                .start_thread_with_session_start_source(
                    config,
                    Some(ThreadStartSource::Startup),
                    provider,
                    /*project*/ None,
                )
                .await
        }
        SessionSelection::Resume(target) => {
            app_server
                .resume_thread(config.clone(), target.thread_id)
                .await
        }
        SessionSelection::Fork(target) => {
            app_server
                .fork_thread(config.clone(), target.thread_id)
                .await
        }
    }
}

/// Shows the loading screen until `start` finishes.
///
/// Input typed while the session loads stays queued for the shell. While the session waits for
/// another writer, the screen says so, the cancel keys or closed input end the wait, and other
/// input is dropped.
///
/// # Errors
///
/// Returns the error from `start`, which is [`writer_handoff::Canceled`] after a cancel, or a
/// terminal error from drawing.
pub(super) async fn show_loading_until_started(
    tui: &mut tui::Tui,
    tui_events: &mut (impl Stream<Item = TuiEvent> + Unpin),
    writer_wait: &mut WriterWait,
    animations: bool,
    start: impl Future<Output = Result<AppServerStartedThread>>,
) -> Result<AppServerStartedThread> {
    tokio::pin!(start);
    let mut tick = ticking_now(STATUS_SPINNER_FRAME_INTERVAL);
    let mut frame = 0usize;
    loop {
        let waiting = writer_wait.borrow().clone();
        tokio::select! {
            biased;
            result = &mut start => return result,
            _ = writer_wait.changed() => {}
            event = tui_events.next(), if waiting.is_some() => {
                if (event.is_none() || matches!(event, Some(TuiEvent::Key(key)) if cancels_handoff(key)))
                    && let Some(waiting) = &waiting {
                    waiting.cancel();
                }
            }
            _ = tick.tick() => {
                let height = tui.terminal.size()?.height;
                let message = if waiting.is_some() { writer_handoff::WAIT_MESSAGE } else { "Loading session..." };
                tui.draw(height, |f| start_logo::render_loading(f.area(), frame, message, f.buffer))?;
                if animations { frame = frame.wrapping_add(1); }
            }
        }
    }
}

/// Whether `key` gives up waiting for another session to release a chat.
pub(super) fn cancels_handoff(key: KeyEvent) -> bool {
    key.kind == KeyEventKind::Press
        && (key.code == KeyCode::Esc
            || key.code == KeyCode::Char('c') && key.modifiers == KeyModifiers::CONTROL)
}

/// Applies the saved interface configuration to the launch session's shell.
///
/// # Errors
///
/// Returns an error if the configured key bindings are invalid.
pub(super) fn configure_shell(
    shell: &mut ShellState,
    tui: &tui::Tui,
    config: &Config,
) -> Result<()> {
    shell.configure_permission_picker(config);
    shell.service_tier_features = config.features.get().clone();
    let invalid_display_items = shell.status_surfaces.configure(config);
    if !invalid_display_items.is_empty() {
        shell.push_error(format!(
            "Unknown title/status items: {}",
            invalid_display_items.join(", ")
        ));
    }
    shell.voice.configure(config);
    shell.keybindings =
        ShellKeymap::from_config(&config.tui_keymap).map_err(|error| eyre!(error))?;
    shell.pets.configure(config, tui.frame_requester());
    shell
        .graphics
        .get_mut()
        .configure(tui.frame_requester(), tui.equation_protocol);
    if shell.equation_preference().is_file()
        && let Err(reason) = shell.graphics.get_mut().enable(CellSize::detect())
    {
        shell.settings.set_error(reason);
    }
    shell.automatic_recap.enabled = config.tui_auto_recap;
    Ok(())
}

#[cfg(test)]
#[path = "launch_tests.rs"]
mod tests;
