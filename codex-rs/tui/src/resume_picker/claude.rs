//! The startup session picker over stored Claude Code sessions.
//!
//! A launch without a Codex sign-in reopens Claude Code sessions, which the
//! Codex app-server cannot list. Rows, previews, and transcripts come from
//! Claude Code's own store and render through the same picker.

use super::BackgroundEvent;
use super::PickerLoadRequest;
use super::PickerLoader;
use super::PickerPage;
use super::ProviderFilter;
use super::SessionListDensity;
use super::SessionPickerAction;
use super::SessionPickerLaunchContext;
use super::SessionSelection;
use super::launch::SessionPickerRunOptions;
use super::launch::SessionPickerViewPersistence;
use super::launch::picker_runtime_keymap;
use super::launch::raw_reasoning_visibility;
use super::launch::run_session_picker_with_loader;
use super::loading::transcript_preview_lines;
use super::row_from_app_server_thread;
use crate::legacy_core::config::Config;
use crate::resume_lookup::ClaudeSessions;
use crate::session_transcript::RawReasoningVisibility;
use crate::session_transcript::thread_to_transcript_lines;
use crate::tui::Tui;
use codex_app_server_client::AppServerRequestHandle;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadSortKey;
use color_eyre::eyre::Result;
use std::cmp::Reverse;
use std::sync::Arc;
use tokio::sync::mpsc;

/// Runs the resume or fork picker over Claude Code sessions.
///
/// `request_handle` only saves the picker's view preference; the sessions
/// themselves never go through the app-server.
pub(crate) async fn run_claude_session_picker(
    tui: &mut Tui,
    config: &Config,
    show_all: bool,
    action: SessionPickerAction,
    sessions: ClaudeSessions,
    request_handle: AppServerRequestHandle,
) -> Result<SessionSelection> {
    let (bg_tx, bg_rx) = mpsc::unbounded_channel();
    let cwd_filter = Some(config.cwd.to_path_buf());
    let runtime_keymap = picker_runtime_keymap(config)?;
    let options = SessionPickerRunOptions {
        show_all,
        filter_cwd: cwd_filter.clone(),
        local_filter_cwd: cwd_filter,
        action,
        launch_context: SessionPickerLaunchContext::Startup,
        provider_filter: ProviderFilter::Any,
        initial_density: SessionListDensity::from(config.tui_session_picker_view),
        view_persistence: Some(SessionPickerViewPersistence { request_handle }),
        pager_keymap: runtime_keymap.pager,
        list_keymap: runtime_keymap.list,
    };
    run_session_picker_with_loader(
        tui,
        options,
        spawn_claude_loader(sessions, raw_reasoning_visibility(config), bg_tx),
        bg_rx,
    )
    .await
}

fn spawn_claude_loader(
    sessions: ClaudeSessions,
    raw_reasoning_visibility: RawReasoningVisibility,
    bg_tx: mpsc::UnboundedSender<BackgroundEvent>,
) -> PickerLoader {
    let (request_tx, mut request_rx) = mpsc::unbounded_channel::<PickerLoadRequest>();

    tokio::spawn(async move {
        while let Some(request) = request_rx.recv().await {
            let event = match request {
                PickerLoadRequest::Page(request) => BackgroundEvent::Page {
                    request_token: request.request_token,
                    search_token: request.search_token,
                    page: sessions
                        .list(request.cwd_filter.as_deref())
                        .await
                        .map(|threads| claude_page(threads, request.sort_key))
                        .map_err(std::io::Error::other),
                },
                PickerLoadRequest::Preview { thread_id } => BackgroundEvent::Preview {
                    thread_id,
                    preview: sessions
                        .read(thread_id)
                        .await
                        .map(|thread| transcript_preview_lines(&thread))
                        .map_err(std::io::Error::other),
                },
                PickerLoadRequest::Transcript { thread_id } => BackgroundEvent::Transcript {
                    thread_id,
                    transcript: sessions
                        .read(thread_id)
                        .await
                        .map(|thread| thread_to_transcript_lines(&thread, raw_reasoning_visibility))
                        .map_err(std::io::Error::other),
                },
            };
            let _ = bg_tx.send(event);
        }
    });

    Arc::new(move |request: PickerLoadRequest| {
        let _ = request_tx.send(request);
    })
}

/// Every matching session as one page, newest first by the picker's sort key.
///
/// Claude Code's store is read whole, so there is never a further page.
fn claude_page(mut threads: Vec<Thread>, sort_key: ThreadSortKey) -> PickerPage {
    threads.sort_by_key(|thread| {
        Reverse(match sort_key {
            ThreadSortKey::CreatedAt => thread.created_at,
            ThreadSortKey::UpdatedAt => thread.updated_at,
            ThreadSortKey::RecencyAt | ThreadSortKey::SectionPosition => {
                thread.recency_at.unwrap_or(thread.created_at)
            }
        })
    });
    let num_scanned_files = threads.len();
    PickerPage {
        rows: threads
            .into_iter()
            .filter_map(|mut thread| {
                // A row's path names a Codex rollout; Claude Code reopens by ID.
                thread.path = None;
                row_from_app_server_thread(thread)
            })
            .collect(),
        next_cursor: None,
        num_scanned_files,
        reached_scan_cap: false,
    }
}

#[cfg(test)]
#[path = "claude_tests.rs"]
mod tests;
