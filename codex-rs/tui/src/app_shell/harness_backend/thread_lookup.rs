//! Looks up one page of the combined session list.
//!
//! Every harness a listing includes is asked at the same time. This module
//! decides whom to ask and what to show when one does not answer; the paging
//! rules are in [`super::thread_list`].

use super::AntigravitySide;
use super::ClaudeSide;
use super::HarnessBackend;
use super::thread_list::MergedCursor;
use super::thread_list::includes_antigravity;
use super::thread_list::includes_claude;
use super::thread_list::merge_page;
use super::thread_list::only_bridged;
use crate::app_shell::backend::SessionBackend;
use azel_antigravity_bridge::ListFilter;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadListCwdFilter;
use codex_app_server_protocol::ThreadListParams;
use codex_app_server_protocol::ThreadListResponse;
use color_eyre::Result;
use color_eyre::eyre::eyre;
use std::future::Future;
use std::time::Duration;

/// How long Codex and Claude Code may each take to list their sessions.
const LIST_BUDGET: Duration = Duration::from_secs(4);

/// How long Antigravity may take to list its conversations, including
/// starting `agy`, before the list is shown without them.
const ANTIGRAVITY_LIST_BUDGET: Duration = Duration::from_secs(3);

impl HarnessBackend {
    /// Lists one page of the sessions of every harness `params` includes.
    pub(super) fn list_threads(
        &self,
        params: ThreadListParams,
    ) -> impl Future<Output = Result<ThreadListResponse>> + Send + 'static {
        let claude = includes_claude(&params).then(|| self.claude.clone());
        let antigravity = includes_antigravity(&params).then(|| self.antigravity.clone());
        let lookup = codex_lookup(&params).map(|(cursor, codex_params)| {
            let codex = codex_params
                .map(|params| SessionBackend::thread_list_in_background(&self.codex, params));
            (cursor, codex)
        });
        async move {
            let (cursor, codex) = lookup?;
            if claude.is_none() && antigravity.is_none() {
                // Preserve server order and both cursors for Codex-only queries.
                return codex
                    .ok_or_else(|| eyre!("The session cursor belongs to a different filter"))?
                    .await;
            }
            let codex_page = async {
                match codex {
                    Some(page) => tokio::time::timeout(LIST_BUDGET, page).await?.map(Some),
                    None => Ok(None),
                }
            };
            let claude_rows = async {
                match &claude {
                    Some(side) => {
                        tokio::time::timeout(LIST_BUDGET, claude_threads(side, &params)).await?
                    }
                    None => Ok(Vec::new()),
                }
            };
            let antigravity_rows = async {
                match &antigravity {
                    Some(side) => antigravity_threads(side, &params).await,
                    None => Vec::new(),
                }
            };
            let (codex_page, claude_rows, antigravity_rows) =
                tokio::join!(codex_page, claude_rows, antigravity_rows);
            let bridged = claude_rows.map(|mut rows| {
                rows.extend(antigravity_rows);
                rows
            });
            combine(&params, &cursor, codex_page, bridged)
        }
    }
}

/// The position a listing continues from, and the page to ask Codex for.
///
/// There is no Codex page once all of its sessions have been shown, or when
/// the listing asks only for bridged harnesses.
///
/// # Errors
///
/// Fails when the cursor is one of Azel's but cannot be read.
fn codex_lookup(
    params: &ThreadListParams,
) -> serde_json::Result<(MergedCursor, Option<ThreadListParams>)> {
    let bridged = includes_claude(params) || includes_antigravity(params);
    let mut cursor = MergedCursor::parse(params.cursor.as_deref())?;
    cursor.codex_done |= bridged && only_bridged(params);
    let codex = (!cursor.codex_done).then(|| {
        let mut codex = params.clone();
        codex.cursor = cursor.codex.clone();
        // Only a merged listing can leave a Codex page partly shown.
        if bridged {
            codex.limit = Some(cursor.codex_request_limit(params));
        }
        codex
    });
    Ok((cursor, codex))
}

/// Merges what the harnesses answered into one page.
///
/// A failed lookup leaves its sessions for a later page while there is
/// something else to show.
///
/// # Errors
///
/// Fails when a lookup failed and the page would be empty. Codex's error is
/// the one reported when both lookups failed.
fn combine(
    params: &ThreadListParams,
    cursor: &MergedCursor,
    codex: Result<Option<ThreadListResponse>>,
    bridged: Result<Vec<Thread>>,
) -> Result<ThreadListResponse> {
    let mut partial_error = None;
    let (codex_page, bridged_threads) = match (codex, bridged) {
        (Ok(page), Ok(rows)) => (page, Some(rows)),
        (Err(error), Ok(rows)) if !rows.is_empty() => {
            tracing::warn!("could not list Codex sessions: {error}");
            partial_error = Some(error);
            (None, Some(rows))
        }
        (Ok(Some(page)), Err(error)) => {
            tracing::warn!("could not list bridged harness sessions: {error}");
            partial_error = Some(error);
            (Some(page), None)
        }
        (Err(error), _) | (_, Err(error)) => return Err(error),
    };
    let page = merge_page(params, cursor, codex_page, bridged_threads.as_deref());
    if page.data.is_empty()
        && let Some(error) = partial_error
    {
        return Err(error);
    }
    Ok(page)
}

/// The Claude Code sessions a listing asks for, newest first.
async fn claude_threads(claude: &ClaudeSide, params: &ThreadListParams) -> Result<Vec<Thread>> {
    let archived = params.archived.unwrap_or(false);
    let threads = claude
        .host
        .list_threads(archived, params.search_term.clone(), claude.fallback_cwd())
        .await?;
    for thread in &threads {
        claude.remember(&thread.id);
    }
    Ok(filter_bridged(params, threads))
}

/// The Antigravity conversations a listing asks for, newest first. A
/// missing, signed-out, or slow Antigravity leaves them out rather than fail
/// the list.
async fn antigravity_threads(side: &AntigravitySide, params: &ThreadListParams) -> Vec<Thread> {
    let filter = ListFilter {
        cwd: None,
        archived: params.archived.unwrap_or(false),
        search: params.search_term.clone(),
    };
    let host = side.host.clone();
    let fallback_cwd = side.fallback_cwd();
    // A listing that runs out of time keeps going, so `agy` is running by
    // the next one.
    let listing = tokio::spawn(async move { host.list_threads(&filter, &fallback_cwd).await });
    match tokio::time::timeout(ANTIGRAVITY_LIST_BUDGET, listing).await {
        Ok(Ok(Ok(threads))) => {
            for thread in &threads {
                side.remember(&thread.id);
            }
            filter_bridged(params, threads)
        }
        Ok(Ok(Err(error))) => {
            tracing::info!("could not list Antigravity conversations: {error}");
            Vec::new()
        }
        Ok(Err(error)) => {
            tracing::warn!("listing Antigravity conversations stopped: {error}");
            Vec::new()
        }
        Err(_) => {
            tracing::info!("Antigravity did not list its conversations in time");
            Vec::new()
        }
    }
}

/// Narrows bridged harness sessions to those the listing asks for.
fn filter_bridged(params: &ThreadListParams, threads: Vec<Thread>) -> Vec<Thread> {
    let excluded = params.excluded_thread_ids.as_deref().unwrap_or_default();
    threads
        .into_iter()
        .filter(|thread| !excluded.contains(&thread.id))
        .filter(|thread| {
            params
                .included_thread_ids
                .as_ref()
                .is_none_or(|ids| ids.contains(&thread.id))
        })
        .filter(|thread| match &params.project_id {
            None => true,
            Some(project) => thread.project_id == *project,
        })
        .filter(|thread| match &params.cwd {
            None => true,
            Some(ThreadListCwdFilter::One(cwd)) => {
                thread.cwd.as_path() == std::path::Path::new(cwd)
            }
            Some(ThreadListCwdFilter::Many(cwds)) => cwds
                .iter()
                .any(|cwd| thread.cwd.as_path() == std::path::Path::new(cwd)),
        })
        .collect()
}

#[cfg(test)]
#[path = "thread_lookup_tests.rs"]
mod tests;
