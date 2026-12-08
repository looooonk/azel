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

fn window(used_percent: i32, duration: i64, resets_at: i64) -> Option<RateLimitWindow> {
    Some(RateLimitWindow {
        used_percent,
        window_duration_mins: Some(duration),
        resets_at: Some(resets_at),
    })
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
        usage_limits(&reply),
        Some(ClaudeRateLimits {
            overall: RateLimitSnapshot {
                limit_id: Some(CLAUDE_LIMIT_ID.to_string()),
                limit_name: Some("Claude Code".to_string()),
                normal_model_slug: None,
                primary: None,
                secondary: window(3, SEVEN_DAYS_MINS, 1_796_338_799),
                credits: None,
                individual_limit: None,
                spend_control_reached: None,
                plan_type: None,
                rate_limit_reached_type: None,
            },
            models: Vec::new(),
        })
    );
}

/// The `limits` list from a Claude Code 2.1.334 reply, with a weekly limit
/// on all usage and another on Fable alone.
fn limits_list() -> Value {
    json!([
        {
            "kind": "weekly_all", "group": "weekly", "percent": 33, "percent_precise": 32.7,
            "resets_at": "2026-12-10T23:00:00.070292+00:00", "severity": "normal",
            "is_active": false, "scope": null,
        },
        {
            "kind": "weekly_scoped", "group": "weekly", "percent": 40, "percent_precise": 39.2,
            "resets_at": "2026-12-10T23:00:00.070443+00:00", "severity": "normal", "is_active": true,
            "scope": {"model": {"display_name": "Fable", "id": null}, "surface": null},
        },
    ])
}

#[test]
fn a_usage_reply_reports_each_model_limit_apart_from_the_overall_limits() {
    let reply = json!({
        "rate_limits_available": true,
        "rate_limits": {
            "five_hour": null,
            "seven_day": {"utilization": 33, "resets_at": "2026-12-10T23:00:00.070292+00:00"},
            "limits": limits_list(),
            "model_scoped": [{"display_name": "Fable", "utilization": 40, "resets_at": "2026-12-10T23:00:00.070443+00:00"}],
        },
    });
    let limits = usage_limits(&reply).expect("limits");
    assert_eq!(
        (
            limits.overall.secondary.clone(),
            limits
                .snapshots()
                .map(|snapshot| (snapshot.limit_id.as_deref(), snapshot.limit_name.as_deref()))
                .collect::<Vec<_>>(),
            limits.models[0].primary.clone(),
            limits.models[0].secondary.clone(),
        ),
        (
            window(33, SEVEN_DAYS_MINS, 1_796_943_600),
            vec![
                (Some(CLAUDE_LIMIT_ID), Some("Claude Code")),
                (Some("claude-code-fable"), Some("Fable")),
            ],
            None,
            window(40, SEVEN_DAYS_MINS, 1_796_943_600),
        )
    );
    assert!(!is_claude_model_limit(CLAUDE_LIMIT_ID));
    assert!(is_claude_model_limit("claude-code-fable"));
}

#[test]
fn one_model_s_limits_share_a_snapshot_and_unscoped_or_unreadable_entries_are_skipped() {
    let mut entries = limits_list();
    let entries = entries.as_array_mut().expect("list");
    entries.extend([
        json!({"group": "session", "percent": 12.6, "scope": {"model": {"display_name": "Fable"}}}),
        json!({"group": "weekly", "percent": 5, "scope": {"model": null, "surface": {"display_name": "Cowork"}}}),
        json!({"group": "weekly", "scope": {"model": {"display_name": "Opus 5.5"}}}),
    ]);
    let reply = json!({"rate_limits_available": true, "rate_limits": {"limits": entries}});
    let models = usage_limits(&reply).expect("limits").models;
    assert_eq!(
        models
            .iter()
            .map(|model| (
                model.limit_id.as_deref(),
                model.primary.clone(),
                model.secondary.as_ref().map(|window| window.used_percent),
            ))
            .collect::<Vec<_>>(),
        vec![(
            Some("claude-code-fable"),
            Some(RateLimitWindow {
                used_percent: 13,
                window_duration_mins: None,
                resets_at: None,
            }),
            Some(40),
        )]
    );
    assert_eq!(model_limit_id("Opus 5.5"), "claude-code-opus-5-5");
}

#[test]
fn api_key_sessions_have_no_plan_limits() {
    assert_eq!(usage_limits(&json!({"rate_limits_available": false})), None);
}
