use super::*;
use pretty_assertions::assert_eq;
use serde_json::json;

#[test]
fn a_rate_limit_event_reports_both_windows_as_percentages() {
    let info: RateLimitInfo = serde_json::from_value(json!({
        "status": "allowed",
        "unifiedWindows": {
            "five_hour": {"utilization": 0.25, "resetsAt": 1_800_000_000},
            "seven_day": {"utilization": 0.031, "resetsAt": 1_800_500_000},
        },
    }))
    .expect("rate limit info");
    let snapshot = rate_limit_snapshot(&info);
    assert_eq!(
        (
            snapshot.limit_id.as_deref(),
            snapshot.primary,
            snapshot.secondary
        ),
        (
            Some(CLAUDE_LIMIT_ID),
            Some(RateLimitWindow {
                used_percent: 25,
                window_duration_mins: Some(FIVE_HOURS_MINS),
                resets_at: Some(1_800_000_000),
            }),
            Some(RateLimitWindow {
                used_percent: 3,
                window_duration_mins: Some(SEVEN_DAYS_MINS),
                resets_at: Some(1_800_500_000),
            }),
        )
    );
}

#[test]
fn a_usage_reply_reports_the_subscription_windows() {
    let reply = json!({
        "subscription_type": "max",
        "rate_limits_available": true,
        "rate_limits": {
            "five_hour": null,
            "seven_day": {"utilization": 3, "resets_at": "2026-12-03T22:59:59.817358+00:00"},
            "extra_usage": {"is_enabled": true, "monthly_limit": 2000, "used_credits": 150, "currency": "USD", "decimal_places": 2},
        },
    });
    assert_eq!(
        usage_snapshot(&reply),
        Some(RateLimitSnapshot {
            limit_id: Some(CLAUDE_LIMIT_ID.to_string()),
            limit_name: Some("Claude Code".to_string()),
            normal_model_slug: None,
            primary: None,
            secondary: Some(RateLimitWindow {
                used_percent: 3,
                window_duration_mins: Some(SEVEN_DAYS_MINS),
                resets_at: Some(1_796_338_799),
            }),
            credits: None,
            individual_limit: None,
            spend_control_reached: None,
            plan_type: None,
            rate_limit_reached_type: None,
        })
    );
}

#[test]
fn api_key_sessions_have_no_plan_limits() {
    assert_eq!(
        usage_snapshot(&json!({"rate_limits_available": false})),
        None
    );
}
