//! Presents Claude subscription limits in the shape of Codex rate-limit
//! snapshots, so the dashboard shows both subscriptions the same way.

use azel_claude_code::protocol::RateLimitInfo;
use codex_app_server_protocol::CreditsSnapshot;
use codex_app_server_protocol::RateLimitSnapshot;
use codex_app_server_protocol::RateLimitWindow;
use serde_json::Value;

/// The limit ID Azel uses for the Claude subscription.
pub const CLAUDE_LIMIT_ID: &str = "claude-code";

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
        None,
        window("five_hour", FIVE_HOURS_MINS),
        window("seven_day", SEVEN_DAYS_MINS),
        None,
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
    let plan = usage.get("subscription_type").and_then(Value::as_str);
    let credits = limits
        .get("extra_usage")
        .filter(|extra| extra.is_object())
        .map(|extra| {
            let enabled = extra.get("is_enabled").and_then(Value::as_bool) == Some(true);
            let amount = |key: &str| extra.get(key).and_then(Value::as_f64).unwrap_or_default();
            let places = extra
                .get("decimal_places")
                .and_then(Value::as_i64)
                .unwrap_or(2);
            let scale = 10f64.powi(i32::try_from(places).unwrap_or(2));
            let currency = extra
                .get("currency")
                .and_then(Value::as_str)
                .unwrap_or("USD");
            CreditsSnapshot {
                has_credits: enabled,
                unlimited: false,
                balance: enabled.then(|| {
                    format!(
                        "{:.2} of {:.2} {currency} extra usage",
                        amount("used_credits") / scale,
                        amount("monthly_limit") / scale
                    )
                }),
            }
        });
    Some(snapshot(
        plan,
        window("five_hour", FIVE_HOURS_MINS),
        window("seven_day", SEVEN_DAYS_MINS),
        credits,
    ))
}

fn snapshot(
    plan: Option<&str>,
    primary: Option<RateLimitWindow>,
    secondary: Option<RateLimitWindow>,
    credits: Option<CreditsSnapshot>,
) -> RateLimitSnapshot {
    let name = match plan {
        Some(plan) if !plan.is_empty() => {
            let mut letters = plan.chars();
            let capitalized: String = letters
                .next()
                .map(|first| first.to_uppercase().chain(letters).collect())
                .unwrap_or_default();
            format!("Claude {capitalized}")
        }
        _ => "Claude".to_string(),
    };
    RateLimitSnapshot {
        limit_id: Some(CLAUDE_LIMIT_ID.to_string()),
        limit_name: Some(name),
        normal_model_slug: None,
        primary,
        secondary,
        credits,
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
