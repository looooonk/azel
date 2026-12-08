//! One page of a harness's sessions, newest first, for `thread/list`.

use anyhow::Context;
use anyhow::Result;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadListResponse;
use serde::Deserialize;
use serde_json::json;
use std::cmp::Reverse;

/// The `thread/list` parameters a bridged harness honors.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct List {
    pub(crate) cursor: Option<String>,
    pub(crate) limit: Option<usize>,
    pub(crate) archived: Option<bool>,
    pub(crate) search_term: Option<String>,
}

/// The page of `data` after `list.cursor`. `data` must be sorted by
/// decreasing recency, then increasing ID, so a cursor stays meaningful
/// when another window deletes or adds a session.
///
/// # Errors
///
/// Fails for a cursor this function did not issue.
pub(crate) fn page(mut data: Vec<Thread>, list: &List) -> Result<ThreadListResponse> {
    let limit = list.limit.unwrap_or(50).clamp(1, 200);
    if let Some(cursor) = &list.cursor {
        let (time, id): (Option<i64>, String) =
            serde_json::from_str(cursor).context("invalid session cursor")?;
        data.retain(|row| (Reverse(row.recency_at), &row.id) > (Reverse(time), &id));
    }
    let next_cursor = if data.len() > limit {
        data.truncate(limit);
        data.last()
            .map(|row| json!([row.recency_at, row.id]).to_string())
    } else {
        None
    };
    Ok(ThreadListResponse {
        data,
        next_cursor,
        backwards_cursor: None,
        read_states: None,
    })
}
