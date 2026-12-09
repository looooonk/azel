use super::*;
use pretty_assertions::assert_eq;

/// What `agy usage --json` 1.5.26 printed, without its descriptions, with
/// both forms of a window that has not started: no reset time, and the epoch.
const USAGE: &str = r#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
    {"name":"Gemini Models","buckets":[
        {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.62,"reset_time":"2026-12-15T19:54:07Z"},
        {"id":"gemini-5h","window":"5h","remaining_fraction":0.988,"reset_time":"2026-12-09T20:32:00Z"}]},
    {"name":"Claude and GPT models","buckets":[
        {"id":"3p-weekly","window":"weekly","remaining_fraction":1},
        {"id":"3p-5h","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}"#;

fn window(used_percent: i32, minutes: i64, resets_at: Option<i64>) -> RateLimitWindow {
    RateLimitWindow {
        used_percent,
        window_duration_mins: Some(minutes),
        resets_at,
    }
}

fn snapshot(
    id: &str,
    name: Option<&str>,
    primary: Option<RateLimitWindow>,
    secondary: Option<RateLimitWindow>,
) -> RateLimitSnapshot {
    RateLimitSnapshot {
        limit_id: Some(id.to_string()),
        limit_name: name.map(str::to_string),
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

fn snapshots(json: &str) -> Vec<RateLimitSnapshot> {
    rate_limit_snapshots(&QuotaReport::parse(json).unwrap())
}

#[test]
fn each_group_is_a_snapshot_with_its_five_hour_and_weekly_limits() {
    assert_eq!(
        snapshots(USAGE),
        vec![
            snapshot(
                ANTIGRAVITY_LIMIT_ID,
                Some("Gemini"),
                Some(window(1, 300, Some(1_796_848_320))),
                Some(window(38, 10_080, Some(1_797_364_447))),
            ),
            snapshot(
                "antigravity-claude-and-gpt",
                Some("Claude and GPT"),
                Some(window(0, 300, None)),
                Some(window(0, 10_080, None)),
            ),
        ]
    );
}

#[test]
fn leaves_out_limits_a_percentage_cannot_show() {
    let report = r#"{"command":{"data":{"groups":[
        {"name":"Credits","buckets":[{"id":"credits","remaining_amount":40}]},
        {"name":"Paused","buckets":[{"id":"off","remaining_fraction":0.5,"disabled":true}]},
        {"name":"Gemini Models","buckets":[{"id":"day","window":"daily","remaining_fraction":0.25},
            {"id":"odd","window":"fortnightly","remaining_fraction":0.5},
            {"id":"hour","window":"1h","remaining_fraction":0.75}]}]}}}"#;
    assert_eq!(
        snapshots(report),
        vec![snapshot(
            ANTIGRAVITY_LIMIT_ID,
            Some("Gemini"),
            Some(window(25, 60, None)),
            Some(window(75, 1_440, None)),
        )]
    );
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
fn names_and_ids_stay_distinct() {
    assert_eq!(short_name("Gemini Models"), "Gemini");
    assert_eq!(short_name(" Claude and GPT models "), "Claude and GPT");
    assert_eq!(short_name("Models"), "Models");
    assert_eq!(short_name(" models"), "models");
    assert_eq!(short_name("Gemini"), "Gemini");

    let report = r#"{"command":{"data":{"groups":[
        {"name":"Gemini Models","buckets":[{"id":"a","window":"5h","remaining_fraction":1}]},
        {"name":"","buckets":[{"id":"b","window":"5h","remaining_fraction":1}]},
        {"name":"Extra","buckets":[{"id":"c","window":"5h","remaining_fraction":1}]},
        {"name":"Extra Models","buckets":[{"id":"d","window":"5h","remaining_fraction":1}]}]}}}"#;
    let ids: Vec<_> = snapshots(report)
        .into_iter()
        .map(|snapshot| (snapshot.limit_id.unwrap(), snapshot.limit_name))
        .collect();
    assert_eq!(
        ids,
        vec![
            (ANTIGRAVITY_LIMIT_ID.to_string(), Some("Gemini".to_string())),
            ("antigravity-1".to_string(), None),
            ("antigravity-extra".to_string(), Some("Extra".to_string())),
            ("antigravity-3".to_string(), Some("Extra".to_string())),
        ]
    );
    assert!(ids.iter().all(|(id, _)| is_antigravity_limit(id)));
    assert!(!is_antigravity_limit("claude-code"));
    assert!(!is_antigravity_limit("antigravityx"));
}
