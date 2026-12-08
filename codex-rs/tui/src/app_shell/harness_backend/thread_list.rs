//! Merges Codex sessions with Claude Code and Antigravity sessions into one
//! recency-ordered list.
//!
//! The Sessions dashboard pages through `thread/list`. Azel wraps Codex's
//! cursor with an independent position for the sessions of bridged
//! harnesses, which it lists in full.

use azel_antigravity_bridge::ANTIGRAVITY_PROVIDER_ID;
use azel_antigravity_bridge::ListFilter;
use azel_claude_bridge::CLAUDE_PROVIDER_ID;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadListCwdFilter;
use codex_app_server_protocol::ThreadListParams;
use codex_app_server_protocol::ThreadListResponse;
use codex_app_server_protocol::ThreadSortKey;
use std::collections::HashSet;

const CURSOR_PREFIX: &str = "azel2|";

/// The upstream page, what has been shown from it, and the last displayed
/// Claude sort key. A newly inserted chat before that key cannot shift the
/// next Claude page.
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub(super) struct MergedCursor {
    claude_after: Option<(i64, String)>,
    /// How cursors issued before `codex_shown` marked the rows already shown:
    /// everything up to this sort key and ID. Only read, never issued.
    codex_after: Option<(i64, String)>,
    pub(super) codex: Option<String>,
    pub(super) codex_done: bool,
    /// The size the Codex page at `codex` was asked for, while part of it is
    /// still to be shown. Cursors issued before sizes were recorded lack it.
    #[serde(default)]
    codex_limit: Option<u32>,
    /// The rows already shown from the Codex page at `codex`, while part of it
    /// is still to be shown. Only rows still on that page are kept.
    #[serde(default)]
    codex_shown: Vec<String>,
}

impl MergedCursor {
    pub(super) fn parse(cursor: Option<&str>) -> serde_json::Result<Self> {
        if let Some(encoded) = cursor.and_then(|s| s.strip_prefix(CURSOR_PREFIX)) {
            return serde_json::from_str(encoded);
        }
        Ok(Self {
            codex: cursor.map(str::to_owned),
            ..Self::default()
        })
    }

    /// The page size to ask Codex for when following this cursor with `params`.
    ///
    /// A Codex page that was only partly shown is asked for again at its first
    /// size, whatever page size the caller asks for now. The rows shown from it
    /// are remembered only while they are on the page, so a smaller page would
    /// show some of them a second time.
    pub(super) fn codex_request_limit(&self, params: &ThreadListParams) -> u32 {
        self.codex_limit.unwrap_or_else(|| requested_limit(params))
    }

    fn encode(&self) -> String {
        format!("{CURSOR_PREFIX}{}", serde_json::json!(self))
    }
}

/// How long Antigravity may take to list its conversations, including
/// starting `agy`, before the list is shown without them.
const ANTIGRAVITY_LIST_BUDGET: std::time::Duration = std::time::Duration::from_secs(3);

/// Whether a listing can include Claude Code sessions at all.
pub(super) fn includes_claude(params: &ThreadListParams) -> bool {
    includes_provider(params, CLAUDE_PROVIDER_ID)
}

/// Whether a listing can include Antigravity conversations at all.
pub(super) fn includes_antigravity(params: &ThreadListParams) -> bool {
    includes_provider(params, ANTIGRAVITY_PROVIDER_ID)
}

/// Whether a listing asks only for sessions of bridged harnesses.
pub(super) fn only_bridged(params: &ThreadListParams) -> bool {
    params.model_providers.as_deref().is_some_and(|providers| {
        !providers.is_empty()
            && providers.iter().all(|provider| {
                provider == CLAUDE_PROVIDER_ID || provider == ANTIGRAVITY_PROVIDER_ID
            })
    })
}

fn includes_provider(params: &ThreadListParams, provider_id: &str) -> bool {
    let provider_allowed = params.model_providers.as_ref().is_none_or(|providers| {
        providers.is_empty() || providers.iter().any(|provider| provider == provider_id)
    });
    provider_allowed
        && params.section_id.as_ref().is_none_or(Option::is_none)
        && params.parent_thread_id.is_none()
        && params.ancestor_thread_id.is_none()
        && params.attached_to_thread_id.is_none()
}

/// Narrows bridged harness sessions to those the listing asks for.
pub(super) fn filter_claude(params: &ThreadListParams, threads: Vec<Thread>) -> Vec<Thread> {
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

/// The Claude Code sessions a listing asks for, newest first.
pub(super) async fn claude_threads(
    claude: &super::ClaudeSide,
    params: &ThreadListParams,
) -> color_eyre::Result<Vec<Thread>> {
    let archived = params.archived.unwrap_or(false);
    let threads = claude
        .host
        .list_threads(archived, params.search_term.clone(), claude.fallback_cwd())
        .await?;
    for thread in &threads {
        claude.remember(&thread.id);
    }
    Ok(filter_claude(params, threads))
}

/// The Antigravity conversations a listing asks for, newest first. A
/// missing, signed-out, or slow Antigravity leaves them out rather than fail
/// the list.
pub(super) async fn antigravity_threads(
    side: &super::AntigravitySide,
    params: &ThreadListParams,
) -> Vec<Thread> {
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
            filter_claude(params, threads)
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

/// Combines one Codex page with the bridged harness sessions that belong on it.
///
/// `claude` holds every matching Claude Code session, in any order. `codex` is
/// the page at the cursor, asked for with [`MergedCursor::codex_request_limit`],
/// or `None` when Codex is finished or its lookup failed.
///
/// At most `params.limit` sessions come back, and the limit may differ from one
/// request to the next. As long as the stored sessions stay the same, following
/// the cursors shows each of them exactly once. That holds when times tie, when
/// a lookup fails on the way, and when Codex returns rows out of time order. In
/// the last two cases a session can come after an older one.
///
/// When sessions change between requests, one that newly enters a partly shown
/// Codex page is still shown, wherever it sorts. One that a newer session
/// pushes from that page onto the next can come back a second time, so callers
/// drop repeated IDs. One that moves to before the cursor is not seen again
/// until the list is loaded from the start.
pub(super) fn merge_page(
    params: &ThreadListParams,
    cursor: &MergedCursor,
    codex: Option<ThreadListResponse>,
    claude: Option<&[Thread]>,
) -> ThreadListResponse {
    let limit = requested_limit(params) as usize;
    let key = params.sort_key.unwrap_or(ThreadSortKey::CreatedAt);
    let ascending = params.sort_direction == Some(codex_app_server_protocol::SortDirection::Asc);
    let order = |t: &Thread, time: i64, id: &str| {
        let cmp = sort_value(t, key)
            .cmp(&time)
            .then_with(|| t.id.as_str().cmp(id));
        if ascending { cmp } else { cmp.reverse() }
    };
    let past = |t: &Thread, boundary: &Option<(i64, String)>| {
        boundary
            .as_ref()
            .is_none_or(|(time, id)| order(t, *time, id).is_gt())
    };
    let position = |t: &Thread| (sort_value(t, key), t.id.clone());

    let codex_failed = codex.is_none() && !cursor.codex_done;
    let (page, mut read_states, codex_next) = codex
        .map(|p| (p.data, p.read_states, p.next_cursor))
        .unwrap_or_default();
    // Claude sessions beyond the page's furthest row wait for a later page. That
    // row is not always the last one. When Codex falls back to listing rollout
    // files it orders them by file time, and a row can still carry the recency
    // its database recorded.
    let times = page.iter().map(|t| sort_value(t, key));
    let furthest = if ascending { times.max() } else { times.min() };
    let end = furthest.filter(|_| codex_next.is_some());
    // Shown rows are told apart by ID. A sort key cannot tell them from a row
    // that entered the page since, after another was archived or updated.
    let shown_before: HashSet<&str> = cursor.codex_shown.iter().map(String::as_str).collect();
    let consumed =
        |t: &Thread| shown_before.contains(t.id.as_str()) || !past(t, &cursor.codex_after);
    let mut candidates: Vec<_> = page
        .iter()
        .filter(|t| !consumed(t))
        .map(|t| (t, false))
        .collect();
    let codex_count = candidates.len();
    let mut more_claude = false;
    for t in claude
        .unwrap_or_default()
        .iter()
        .filter(|t| past(t, &cursor.claude_after))
    {
        let time = sort_value(t, key);
        if end.is_some_and(|end| if ascending { time > end } else { time < end }) {
            more_claude = true;
        } else {
            candidates.push((t, true));
        }
    }
    // Partition references before sorting. Large histories need only one page
    // of sorted, cloned Thread values.
    let compare =
        |a: &(&Thread, bool), b: &(&Thread, bool)| order(a.0, sort_value(b.0, key), &b.0.id);
    let overflow = candidates.len() > limit;
    if overflow {
        candidates.select_nth_unstable_by(limit, compare);
        candidates.truncate(limit);
    }
    candidates.sort_by(compare);
    let shown_codex = candidates
        .iter()
        .filter(|(_, is_claude)| !is_claude)
        .count();
    let repeat_codex = shown_codex < codex_count;
    let codex_shown = if repeat_codex {
        let shown_now: HashSet<&str> = candidates
            .iter()
            .filter(|(_, is_claude)| !is_claude)
            .map(|(t, _)| t.id.as_str())
            .collect();
        page.iter()
            .filter(|t| consumed(t) || shown_now.contains(t.id.as_str()))
            .map(|t| t.id.clone())
            .collect()
    } else if codex_failed {
        cursor.codex_shown.clone()
    } else {
        Vec::new()
    };
    let mut claude_after = cursor.claude_after.clone();
    if claude.is_some()
        && let Some((last, _)) = candidates.last()
        && past(last, &claude_after)
    {
        claude_after = Some(position(last));
    }
    let next = MergedCursor {
        claude_after,
        codex_after: cursor.codex_after.clone().filter(|_| codex_failed),
        codex_done: !codex_failed && !repeat_codex && codex_next.is_none(),
        codex: if codex_failed || repeat_codex {
            cursor.codex.clone()
        } else {
            codex_next
        },
        codex_limit: if repeat_codex {
            Some(cursor.codex_request_limit(params))
        } else {
            cursor.codex_limit.filter(|_| codex_failed)
        },
        codex_shown,
    };
    if let Some(states) = &mut read_states {
        states.retain(|id, _| candidates.iter().any(|(t, _)| &t.id == id));
    }
    let retry_claude = claude.is_none() && !candidates.is_empty();
    ThreadListResponse {
        data: candidates.into_iter().map(|(t, _)| t.clone()).collect(),
        read_states,
        next_cursor: (overflow || more_claude || retry_claude || !next.codex_done)
            .then(|| next.encode()),
        backwards_cursor: None,
    }
}

/// The number of sessions a listing asks for.
fn requested_limit(params: &ThreadListParams) -> u32 {
    params
        .limit
        .unwrap_or(super::super::sessions::SESSION_LIST_LIMIT)
        .max(1)
}

fn sort_value(thread: &Thread, key: ThreadSortKey) -> i64 {
    match key {
        ThreadSortKey::CreatedAt => thread.created_at,
        ThreadSortKey::UpdatedAt => thread.updated_at,
        ThreadSortKey::RecencyAt | ThreadSortKey::SectionPosition => {
            thread.recency_at.unwrap_or(thread.created_at)
        }
    }
}

#[cfg(test)]
#[path = "thread_list_tests.rs"]
mod tests;
