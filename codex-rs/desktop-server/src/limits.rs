//! Shapes a bridged harness's usage limits like Codex's
//! `account/rateLimits/read` result, so the desktop client reads every
//! harness's limits the same way.

use codex_app_server_protocol::RateLimitSnapshot;
use serde_json::Value;
use serde_json::json;
use std::collections::HashMap;

/// The main limits under `rateLimits`, and every snapshot, the main one
/// included, by limit ID under `rateLimitsByLimitId`. `snapshots` lists the
/// main limits first; when it is empty, `rateLimits` is null.
pub(crate) fn rate_limits_result<'a>(
    snapshots: impl IntoIterator<Item = &'a RateLimitSnapshot>,
) -> Value {
    let mut snapshots = snapshots.into_iter().peekable();
    let Some(&main) = snapshots.peek() else {
        return json!({"rateLimits": null});
    };
    let by_id: HashMap<_, _> = snapshots
        .filter_map(|snapshot| Some((snapshot.limit_id.as_deref()?, snapshot)))
        .collect();
    json!({"rateLimits": main, "rateLimitsByLimitId": by_id})
}

#[cfg(test)]
#[path = "limits_tests.rs"]
mod tests;
