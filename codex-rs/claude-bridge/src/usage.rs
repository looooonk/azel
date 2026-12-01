//! Presents Claude subscription limits in the shape of Codex rate-limit
//! snapshots, so the dashboard shows both subscriptions the same way.

use azel_claude_code::protocol::RateLimitInfo;
use codex_app_server_protocol::RateLimitSnapshot;
use codex_app_server_protocol::RateLimitWindow;
use serde_json::Value;

/// The limit ID Azel uses for the Claude subscription.
pub const CLAUDE_LIMIT_ID: &str = "claude-code";

/// The name the dashboard shows for the Claude subscription's limits.
const CLAUDE_LIMIT_NAME: &str = "Claude Code";

const FIVE_HOURS_MINS: i64 = 5 * 60;
const SEVEN_DAYS_MINS: i64 = 7 * 24 * 60;

/// Converts a `rate_limit_event`, whose utilization is a fraction of one.
pub(crate) fn rate_limit_snapshot(info: &RateLimitInfo) -> RateLimitSnapshot {
    let window = |name: &str, duration: i64| {
        let window = info.windows.get(name)?;
        let utilization = window.get("utilization").and_then(Value::as_f64)?;
        Some(RateLimitWindow {
            used_percent: percent(utilization * 100.0),
            window_duration_mins: Some(duration),
            resets_at: window.get("resetsAt").and_then(Value::as_i64),
        })
    };
    snapshot(
        window("five_hour", FIVE_HOURS_MINS),
        window("seven_day", SEVEN_DAYS_MINS),
    )
}

/// Converts the reply to a `get_usage` request, whose utilization is a percentage.
pub(crate) fn usage_snapshot(usage: &Value) -> Option<RateLimitSnapshot> {
    if usage.get("rate_limits_available").and_then(Value::as_bool) != Some(true) {
        return None;
    }
    let limits = usage.get("rate_limits")?;
    let window = |name: &str, duration: i64| {
        let window = limits.get(name).filter(|window| window.is_object())?;
        let utilization = window.get("utilization").and_then(Value::as_f64)?;
        let resets_at = window
            .get("resets_at")
            .and_then(Value::as_str)
            .and_then(|stamp| chrono::DateTime::parse_from_rfc3339(stamp).ok())
            .map(|stamp| stamp.timestamp());
        Some(RateLimitWindow {
            used_percent: percent(utilization),
            window_duration_mins: Some(duration),
            resets_at,
        })
    };
    Some(snapshot(
        window("five_hour", FIVE_HOURS_MINS),
        window("seven_day", SEVEN_DAYS_MINS),
    ))
}

fn snapshot(
    primary: Option<RateLimitWindow>,
    secondary: Option<RateLimitWindow>,
) -> RateLimitSnapshot {
    RateLimitSnapshot {
        limit_id: Some(CLAUDE_LIMIT_ID.to_string()),
        limit_name: Some(CLAUDE_LIMIT_NAME.to_string()),
        normal_model_slug: None,
        primary,
        secondary,
        credits: None,
        individual_limit: None,
        spend_control_reached: None,
        plan_type: None,
        rate_limit_reached_type: None,
    }
}

fn percent(value: f64) -> i32 {
    // Clamped, so the conversion cannot overflow.
    value.round().clamp(0.0, 100.0) as i32
}

#[cfg(test)]
#[path = "usage_tests.rs"]
mod tests;
