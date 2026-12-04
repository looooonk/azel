//! Merges Codex and Claude Code sessions into one recency-ordered list.
//!
//! The Sessions dashboard pages through `thread/list`. Azel wraps Codex's
//! cursor with independent positions for the two providers.

use azel_claude_bridge::CLAUDE_PROVIDER_ID;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadListCwdFilter;
use codex_app_server_protocol::ThreadListParams;
use codex_app_server_protocol::ThreadListResponse;
use codex_app_server_protocol::ThreadSortKey;

const CURSOR_PREFIX: &str = "azel2|";

/// The upstream page and the last displayed sort key. A newly inserted chat
/// before this boundary cannot shift the next Claude page.
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub(super) struct MergedCursor {
    claude_after: Option<(i64, String)>,
    codex_after: Option<(i64, String)>,
    pub(super) codex: Option<String>,
    pub(super) codex_done: bool,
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

    fn encode(&self) -> String {
        format!("{CURSOR_PREFIX}{}", serde_json::json!(self))
    }
}

/// Whether a listing can include Claude Code sessions at all.
pub(super) fn includes_claude(params: &ThreadListParams) -> bool {
    let provider_allowed = params.model_providers.as_ref().is_none_or(|providers| {
        providers.is_empty()
            || providers
                .iter()
                .any(|provider| provider == CLAUDE_PROVIDER_ID)
    });
    provider_allowed
        && params.section_id.as_ref().is_none_or(Option::is_none)
        && params.parent_thread_id.is_none()
        && params.ancestor_thread_id.is_none()
        && params.attached_to_thread_id.is_none()
}

/// Narrows Claude Code sessions to those the listing asks for.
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

/// Combines one Codex page with the Claude Code sessions that belong on it.
///
/// `claude` holds every matching Claude Code session, newest first.
///
/// Follow a cursor with the `limit` it was issued for. A Codex page that was
/// only partly shown is fetched again, and the rows already shown are told
/// apart by sort key and ID. Codex orders by milliseconds, so that split is
/// only right when the same rows come back.
pub(super) fn merge_page(
    params: &ThreadListParams,
    cursor: &MergedCursor,
    codex: Option<ThreadListResponse>,
    claude: Option<&[Thread]>,
) -> ThreadListResponse {
    let limit = params
        .limit
        .unwrap_or(super::super::sessions::SESSION_LIST_LIMIT)
        .max(1) as usize;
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
    let end = codex_next
        .as_ref()
        .and_then(|_| page.last())
        .map(|t| sort_value(t, key));
    let mut candidates: Vec<_> = page
        .iter()
        .filter(|t| past(t, &cursor.codex_after))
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
    let codex_after = if codex_failed || repeat_codex {
        candidates
            .iter()
            .rev()
            .find(|(_, is_claude)| !is_claude)
            .map(|(t, _)| position(t))
            .or_else(|| cursor.codex_after.clone())
    } else {
        None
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
        codex_after,
        codex_done: !codex_failed && !repeat_codex && codex_next.is_none(),
        codex: if codex_failed || repeat_codex {
            cursor.codex.clone()
        } else {
            codex_next
        },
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
