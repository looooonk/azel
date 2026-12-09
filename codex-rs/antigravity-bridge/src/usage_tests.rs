use super::*;
use pretty_assertions::assert_eq;

/// What `agy usage --json` 1.5.26 printed, without its descriptions.
const USAGE: &str = r#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
    {"name":"Gemini Models","buckets":[
        {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.62,"reset_time":"2026-12-15T19:54:07Z"},
        {"id":"gemini-5h","window":"5h","remaining_fraction":0.988,"reset_time":"2026-12-09T20:32:00Z"}]},
    {"name":"Claude and GPT models","buckets":[
        {"id":"3p-weekly","window":"weekly","remaining_fraction":0.1},
        {"id":"3p-5h","window":"5h","remaining_fraction":0.2,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}"#;

fn window(used_percent: i32, minutes: i64, resets_at: Option<i64>) -> RateLimitWindow {
    RateLimitWindow {
        used_percent,
        window_duration_mins: Some(minutes),
        resets_at,
    }
}

fn snapshot(
    primary: Option<RateLimitWindow>,
    secondary: Option<RateLimitWindow>,
) -> RateLimitSnapshot {
    RateLimitSnapshot {
        limit_id: Some(ANTIGRAVITY_LIMIT_ID.to_string()),
        limit_name: Some("Antigravity".to_string()),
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

fn parsed(json: &str) -> Option<RateLimitSnapshot> {
    rate_limit_snapshot(&QuotaReport::parse(json).unwrap())
}

#[test]
fn reports_only_the_gemini_models_five_hour_and_weekly_limits() {
    assert_eq!(
        parsed(USAGE),
        Some(snapshot(
            Some(window(1, 300, Some(1_796_848_320))),
            Some(window(38, 10_080, Some(1_797_364_447))),
        ))
    );
}

#[test]
fn a_window_that_has_not_started_has_no_reset_time() {
    let report = r#"{"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[
        {"id":"gemini-weekly","window":"weekly","remaining_fraction":1},
        {"id":"gemini-5h","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}"#;
    assert_eq!(
        parsed(report),
        Some(snapshot(
            Some(window(0, 300, None)),
            Some(window(0, 10_080, None))
        ))
    );
}

#[test]
fn leaves_out_limits_a_percentage_cannot_show() {
    let report = r#"{"command":{"data":{"groups":[
        {"name":"Gemini Models","buckets":[
            {"id":"credits","remaining_amount":40},
            {"id":"off","window":"5h","remaining_fraction":0.5,"disabled":true},
            {"id":"day","window":"daily","remaining_fraction":0.25},
            {"id":"odd","window":"fortnightly","remaining_fraction":0.5},
            {"id":"hour","window":"1h","remaining_fraction":0.75}]}]}}}"#;
    assert_eq!(
        parsed(report),
        Some(snapshot(
            Some(window(25, 60, None)),
            Some(window(75, 1_440, None))
        ))
    );
}

#[test]
fn reports_nothing_without_a_gemini_limit_to_show() {
    let other_groups = r#"{"command":{"data":{"groups":[{"name":"Claude and GPT models",
        "buckets":[{"id":"3p-5h","window":"5h","remaining_fraction":0.5}]}]}}}"#;
    let only_units = r#"{"command":{"data":{"groups":[{"name":"Gemini Models",
        "buckets":[{"id":"credits","remaining_amount":40}]}]}}}"#;
    assert_eq!((parsed(other_groups), parsed(only_units)), (None, None));
}

#[test]
fn reads_the_window_lengths_antigravity_names() {
    let cases = [
        ("5h", Some(300)),
        ("weekly", Some(MINUTES_PER_WEEK)),
        ("Daily", Some(MINUTES_PER_DAY)),
        ("30m", Some(30)),
        ("2d", Some(2 * MINUTES_PER_DAY)),
        ("1w", Some(MINUTES_PER_WEEK)),
        ("0h", None),
        ("h", None),
        ("monthly", None),
        ("", None),
    ];
    assert_eq!(
        cases.map(|(window, _)| (window, window_minutes(window))),
        cases
    );
}

#[test]
fn recognizes_the_gemini_group_by_its_name() {
    let cases = [
        ("Gemini Models", true),
        (" gemini ", true),
        ("Claude and GPT models", false),
        ("Gem", false),
        ("", false),
    ];
    assert_eq!(cases.map(|(name, _)| (name, is_gemini_group(name))), cases);
}
