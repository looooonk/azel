//! Merges Codex and Claude Code sessions into one recency-ordered list.
//!
//! The Sessions dashboard pages through `thread/list`. Azel wraps Codex's
//! cursor in a composite cursor that also records how many Claude Code
//! sessions earlier pages showed, so each page interleaves both harnesses
//! in the same order a single store would.

use azel_claude_bridge::CLAUDE_PROVIDER_ID;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadListCwdFilter;
use codex_app_server_protocol::ThreadListParams;
use codex_app_server_protocol::ThreadListResponse;
use codex_app_server_protocol::ThreadSortKey;

const CURSOR_PREFIX: &str = "azel1|";

/// Where a merged listing continues.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(super) struct MergedCursor {
    /// Claude Code sessions already shown.
    pub(super) claude_offset: usize,
    /// Codex's own cursor, when Codex has more sessions.
    pub(super) codex: Option<String>,
    /// Whether Codex has no more sessions.
    pub(super) codex_done: bool,
}

impl MergedCursor {
    pub(super) fn parse(cursor: Option<&str>) -> Self {
        let Some(rest) = cursor.and_then(|cursor| cursor.strip_prefix(CURSOR_PREFIX)) else {
            return Self {
                claude_offset: 0,
                codex: cursor.map(str::to_string),
                codex_done: false,
            };
        };
        let mut parts = rest.splitn(3, '|');
        let claude_offset = parts
            .next()
            .and_then(|offset| offset.parse().ok())
            .unwrap_or(0);
        let codex_done = parts.next() == Some("1");
        let codex = parts
            .next()
            .filter(|cursor| !cursor.is_empty())
            .map(str::to_string);
        Self {
            claude_offset,
            codex,
            codex_done,
        }
    }

    fn encode(&self) -> String {
        let done = if self.codex_done { "1" } else { "0" };
        let codex = self.codex.as_deref().unwrap_or_default();
        format!("{CURSOR_PREFIX}{}|{done}|{codex}", self.claude_offset)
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
) -> Vec<Thread> {
    let archived = params.archived.unwrap_or(false);
    match claude
        .host
        .list_threads(archived, params.search_term.clone(), claude.fallback_cwd())
        .await
    {
        Ok(threads) => {
            for thread in &threads {
                claude.remember(&thread.id);
            }
            filter_claude(params, threads)
        }
        Err(error) => {
            tracing::warn!("could not list Claude Code sessions: {error}");
            Vec::new()
        }
    }
}

/// Combines one Codex page with the Claude Code sessions that belong on it.
///
/// `claude` holds every matching Claude Code session, newest first.
pub(super) fn merge_page(
    params: &ThreadListParams,
    cursor: &MergedCursor,
    codex: Option<ThreadListResponse>,
    claude: &[Thread],
) -> ThreadListResponse {
    let limit = params
        .limit
        .unwrap_or(super::super::sessions::SESSION_LIST_LIMIT) as usize;
    let key = params.sort_key.unwrap_or(ThreadSortKey::RecencyAt);
    let remaining = claude.get(cursor.claude_offset..).unwrap_or_default();
    let (mut data, read_states, codex_next) = match codex {
        Some(page) => (page.data, page.read_states, page.next_cursor),
        None => (Vec::new(), None, None),
    };
    let taken = match (&codex_next, data.last()) {
        // More Codex sessions follow, so only Claude Code sessions at least as
        // recent as this page's oldest belong here.
        (Some(_), Some(oldest)) => {
            let boundary = sort_value(oldest, key);
            remaining
                .iter()
                .take_while(|thread| sort_value(thread, key) >= boundary)
                .count()
        }
        (Some(_), None) => 0,
        (None, _) => remaining.len().min(limit.saturating_sub(data.len()).max(1)),
    };
    data.extend(remaining[..taken].iter().cloned());
    data.sort_by(|a, b| {
        sort_value(b, key)
            .cmp(&sort_value(a, key))
            .then_with(|| a.id.cmp(&b.id))
    });
    let next = MergedCursor {
        claude_offset: cursor.claude_offset + taken,
        codex_done: codex_next.is_none(),
        codex: codex_next,
    };
    let more = !next.codex_done || next.claude_offset < claude.len();
    ThreadListResponse {
        data,
        read_states,
        next_cursor: more.then(|| next.encode()),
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
