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
fn a_usage_reply_reports_the_subscription_and_extra_usage() {
    let reply = json!({
        "subscription_type": "max",
        "rate_limits_available": true,
        "rate_limits": {
            "five_hour": null,
            "seven_day": {"utilization": 3, "resets_at": "2026-12-03T22:59:59.817358+00:00"},
            "extra_usage": {"is_enabled": true, "monthly_limit": 2000, "used_credits": 150, "currency": "USD", "decimal_places": 2},
        },
    });
    let snapshot = usage_snapshot(&reply).expect("plan limits apply");
    assert_eq!(
        (
            snapshot.limit_name.as_deref(),
            snapshot.primary,
            snapshot
                .secondary
                .map(|window| (window.used_percent, window.resets_at)),
            snapshot.credits.and_then(|credits| credits.balance),
        ),
        (
            Some("Claude Code"),
            None,
            Some((3, Some(1_796_338_799))),
            Some("1.50/20.00 USD".to_string()),
        )
    );
}

#[test]
fn extra_usage_that_is_used_up_differs_from_extra_usage_that_is_off() {
    let credits = |extra_usage: Value| {
        usage_snapshot(&json!({
            "rate_limits_available": true,
            "rate_limits": {"extra_usage": extra_usage},
        }))
        .and_then(|snapshot| snapshot.credits)
    };
    assert_eq!(
        [
            credits(json!({"is_enabled": false, "disabled_reason": "out_of_credits"})),
            credits(json!({"is_enabled": false, "disabled_reason": "user_disabled"})),
        ],
        [
            Some(CreditsSnapshot {
                has_credits: false,
                unlimited: false,
                balance: None,
            }),
            Some(CreditsSnapshot {
                has_credits: false,
                unlimited: false,
                balance: Some("off".to_string()),
            }),
        ]
    );
}

#[test]
fn api_key_sessions_have_no_plan_limits() {
    assert_eq!(
        usage_snapshot(&json!({"rate_limits_available": false})),
        None
    );
}
