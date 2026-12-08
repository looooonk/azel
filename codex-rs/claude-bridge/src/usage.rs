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

/// How the limit ID of a limit on one model's usage begins, as in `claude-code-fable`.
const MODEL_LIMIT_ID_PREFIX: &str = "claude-code-";

const FIVE_HOURS_MINS: i64 = 5 * 60;
const SEVEN_DAYS_MINS: i64 = 7 * 24 * 60;

/// The Claude subscription's limits, as a usage read reports them.
#[derive(Debug, Clone, PartialEq)]
pub struct ClaudeRateLimits {
    /// Limits on all of the subscription's usage, under [`CLAUDE_LIMIT_ID`].
    pub overall: RateLimitSnapshot,
    /// Limits on one model's usage each, such as a weekly Fable limit. A
    /// model's usage also counts toward `overall`.
    pub models: Vec<RateLimitSnapshot>,
}

impl ClaudeRateLimits {
    /// Every snapshot, the overall limits first.
    pub fn snapshots(&self) -> impl Iterator<Item = &RateLimitSnapshot> {
        std::iter::once(&self.overall).chain(&self.models)
    }
}

/// Whether `limit_id` names one of [`ClaudeRateLimits::models`].
pub fn is_claude_model_limit(limit_id: &str) -> bool {
    limit_id.starts_with(MODEL_LIMIT_ID_PREFIX)
}

/// Converts a `rate_limit_event`, whose utilization is a fraction of one.
///
/// The event reports only the overall windows. It can carry other windows,
/// such as `seven_day_overage_included`, but none of them name a model.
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
        CLAUDE_LIMIT_ID,
        CLAUDE_LIMIT_NAME,
        window("five_hour", FIVE_HOURS_MINS),
        window("seven_day", SEVEN_DAYS_MINS),
    )
}

/// Converts the reply to a `get_usage` request, whose utilization is a percentage.
pub(crate) fn usage_limits(usage: &Value) -> Option<ClaudeRateLimits> {
    if usage.get("rate_limits_available").and_then(Value::as_bool) != Some(true) {
        return None;
    }
    let limits = usage.get("rate_limits")?;
    let window = |name: &str, duration: i64| {
        let window = limits.get(name).filter(|window| window.is_object())?;
        let utilization = window.get("utilization").and_then(Value::as_f64)?;
        Some(usage_window(utilization, Some(duration), window))
    };
    Some(ClaudeRateLimits {
        overall: snapshot(
            CLAUDE_LIMIT_ID,
            CLAUDE_LIMIT_NAME,
            window("five_hour", FIVE_HOURS_MINS),
            window("seven_day", SEVEN_DAYS_MINS),
        ),
        models: model_limits(limits),
    })
}

/// Reads the entries of the `limits` list that are scoped to one model, such
/// as `{"group": "weekly", "percent": 40, "scope": {"model": {"display_name": "Fable"}}}`.
///
/// Entries for the same model share one snapshot: a weekly window takes the
/// place the overall weekly window has, and any other the short-term place.
fn model_limits(limits: &Value) -> Vec<RateLimitSnapshot> {
    let mut models: Vec<RateLimitSnapshot> = Vec::new();
    let entries = limits.get("limits").and_then(Value::as_array);
    for entry in entries.into_iter().flatten() {
        let Some(name) = entry
            .pointer("/scope/model/display_name")
            .and_then(Value::as_str)
        else {
            continue;
        };
        let Some(used) = entry.get("percent").and_then(Value::as_f64) else {
            continue;
        };
        let weekly = entry.get("group").and_then(Value::as_str) == Some("weekly");
        let window = usage_window(used, weekly.then_some(SEVEN_DAYS_MINS), entry);
        let id = model_limit_id(name);
        let index = models
            .iter()
            .position(|model| model.limit_id.as_deref() == Some(id.as_str()))
            .unwrap_or_else(|| {
                models.push(snapshot(
                    &id, name, /*primary*/ None, /*secondary*/ None,
                ));
                models.len() - 1
            });
        let model = &mut models[index];
        if weekly {
            model.secondary = Some(window);
        } else {
            model.primary = Some(window);
        }
    }
    models
}

/// A model's limit ID, from its display name: `Fable` becomes `claude-code-fable`.
fn model_limit_id(model: &str) -> String {
    let slug: String = model
        .chars()
        .map(|c| {
            if c.is_alphanumeric() {
                c.to_ascii_lowercase()
            } else {
                '-'
            }
        })
        .collect();
    format!("{MODEL_LIMIT_ID_PREFIX}{slug}")
}

/// A window from a usage reply, whose reset time is an RFC 3339 `resets_at`.
fn usage_window(used_percent: f64, duration: Option<i64>, window: &Value) -> RateLimitWindow {
    let resets_at = window
        .get("resets_at")
        .and_then(Value::as_str)
        .and_then(|stamp| chrono::DateTime::parse_from_rfc3339(stamp).ok())
        .map(|stamp| stamp.timestamp());
    RateLimitWindow {
        used_percent: percent(used_percent),
        window_duration_mins: duration,
        resets_at,
    }
}

fn snapshot(
    limit_id: &str,
    limit_name: &str,
    primary: Option<RateLimitWindow>,
    secondary: Option<RateLimitWindow>,
) -> RateLimitSnapshot {
    RateLimitSnapshot {
        limit_id: Some(limit_id.to_string()),
        limit_name: Some(limit_name.to_string()),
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
