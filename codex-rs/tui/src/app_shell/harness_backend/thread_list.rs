//! Merges Codex sessions with Claude Code and Antigravity sessions into one
//! recency-ordered list.
//!
//! The Sessions dashboard pages through `thread/list`. Azel wraps Codex's
//! cursor with a position for each bridged harness. [`super::thread_lookup`]
//! lists their sessions in full on every request.

use crate::harness::Harness;
use azel_antigravity_bridge::ANTIGRAVITY_PROVIDER_ID;
use azel_claude_bridge::CLAUDE_PROVIDER_ID;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadListParams;
use codex_app_server_protocol::ThreadListResponse;
use codex_app_server_protocol::ThreadSortKey;
use std::collections::HashSet;

const CURSOR_PREFIX: &str = "azel2|";

type SortPosition = (i64, String);

/// Absent on older cursors, which used `claude_after` for both bridges.
/// An explicit `after: None` means this source has yet to answer at all.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
struct BridgePosition {
    after: Option<SortPosition>,
}

/// Codex supplies a paged cursor. Each bridge returns all matching sessions,
/// so its position is the last displayed sort key, with the ID breaking ties.
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub(super) struct MergedCursor {
    claude_after: Option<SortPosition>,
    /// Store a separate boundary only while a failed lookup has put one
    /// provider behind the other. Keep the common case wire-compatible.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    antigravity: Option<BridgePosition>,
    /// Retry the optional harness only if its last listing had rows left.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub(super) antigravity_pending: bool,
    /// How cursors issued before `codex_shown` marked the rows already shown:
    /// everything up to this sort key and ID. Only read, never issued.
    codex_after: Option<SortPosition>,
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

/// Combines one Codex page with the bridged harness sessions that belong on it.
///
/// Each bridge supplies all matches, or `None` on a failed lookup. `codex` is
/// the page at the cursor, asked for with [`MergedCursor::codex_request_limit`],
/// or `None` when Codex is finished or its lookup failed.
///
/// At most `params.limit` sessions come back, and the limit may differ from one
/// request to the next. As long as the stored sessions stay the same, following
/// the cursors shows each known session exactly once. That holds when times tie, when
/// a lookup fails on the way, and when Codex returns rows out of time order. In
/// the last two cases a session can come after an older one. An optional
/// Antigravity install that never answers contributes no known sessions.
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
    antigravity: Option<&[Thread]>,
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
    let past = |t: &Thread, boundary: &Option<SortPosition>| {
        boundary
            .as_ref()
            .is_none_or(|(time, id)| order(t, *time, id).is_gt())
    };
    let position = |t: &Thread| (sort_value(t, key), t.id.clone());

    let codex_failed = codex.is_none() && !cursor.codex_done;
    let (page, mut read_states, codex_next) = codex
        .map(|p| (p.data, p.read_states, p.next_cursor))
        .unwrap_or_default();
    // Bridged sessions beyond the page's furthest row wait for a later page. That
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
        .map(|t| (t, Harness::Codex))
        .collect();
    let codex_count = candidates.len();
    let antigravity_after = cursor
        .antigravity
        .as_ref()
        .map_or(&cursor.claude_after, |position| &position.after);
    let mut more_bridged = false;
    let mut remaining_antigravity = 0;
    for (rows, boundary, source) in [
        (claude, &cursor.claude_after, Harness::ClaudeCode),
        (antigravity, antigravity_after, Harness::Antigravity),
    ] {
        for t in rows
            .unwrap_or_default()
            .iter()
            .filter(|t| past(t, boundary))
        {
            if source == Harness::Antigravity {
                remaining_antigravity += 1;
            }
            let time = sort_value(t, key);
            if end.is_some_and(|end| if ascending { time > end } else { time < end }) {
                more_bridged = true;
            } else {
                candidates.push((t, source));
            }
        }
    }
    // Partition references before sorting. Large histories need only one page
    // of sorted, cloned Thread values.
    let compare =
        |a: &(&Thread, Harness), b: &(&Thread, Harness)| order(a.0, sort_value(b.0, key), &b.0.id);
    let overflow = candidates.len() > limit;
    if overflow {
        candidates.select_nth_unstable_by(limit, compare);
        candidates.truncate(limit);
    }
    candidates.sort_by(compare);
    let mut shown_codex = 0;
    for (_, source) in &candidates {
        match source {
            Harness::Codex => shown_codex += 1,
            Harness::Antigravity => remaining_antigravity -= 1,
            Harness::ClaudeCode => {}
        }
    }
    let repeat_codex = shown_codex < codex_count;
    let codex_shown = if repeat_codex {
        let shown_now: HashSet<&str> = candidates
            .iter()
            .filter(|(_, source)| *source == Harness::Codex)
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
    // An unavailable provider made no progress. A recovering one may
    // return newer rows, which must not move the other cursor backwards.
    let advance = |available: bool, before: &Option<SortPosition>| {
        if available
            && let Some((last, _)) = candidates.last()
            && past(last, before)
        {
            return Some(position(last));
        }
        before.clone()
    };
    let claude_after = advance(claude.is_some(), &cursor.claude_after);
    let retry_antigravity = antigravity.is_none() && cursor.antigravity_pending;
    let antigravity = if cursor.antigravity.is_none() && claude.is_some() == antigravity.is_some() {
        None
    } else {
        let after = advance(antigravity.is_some(), antigravity_after);
        (after != claude_after).then_some(BridgePosition { after })
    };
    let next = MergedCursor {
        claude_after,
        antigravity,
        antigravity_pending: retry_antigravity || remaining_antigravity > 0,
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
    let retry_bridge = (claude.is_none() || retry_antigravity) && !candidates.is_empty();
    ThreadListResponse {
        data: candidates.into_iter().map(|(t, _)| t.clone()).collect(),
        read_states,
        next_cursor: (overflow || more_bridged || retry_bridge || !next.codex_done)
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
