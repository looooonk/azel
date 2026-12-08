use super::*;
use codex_app_server_protocol::RateLimitSnapshot;
use codex_app_server_protocol::RateLimitWindow;
use pretty_assertions::assert_eq;

fn snapshot(limit_id: &str, weekly_used_percent: i32) -> RateLimitSnapshot {
    RateLimitSnapshot {
        limit_id: Some(limit_id.to_string()),
        limit_name: None,
        normal_model_slug: None,
        primary: None,
        secondary: Some(RateLimitWindow {
            used_percent: weekly_used_percent,
            window_duration_mins: Some(10_080),
            resets_at: None,
        }),
        credits: None,
        individual_limit: None,
        spend_control_reached: None,
        plan_type: None,
        rate_limit_reached_type: None,
    }
}

#[test]
fn claude_limits_read_like_codex_limits_with_each_model_by_id() {
    let result = rate_limits_result(Some(ClaudeRateLimits {
        overall: snapshot("claude-code", 33),
        models: vec![snapshot("claude-code-fable", 40)],
    }));
    let used = |limits: &Value| limits["secondary"]["usedPercent"].clone();
    let by_id = &result["rateLimitsByLimitId"];
    assert_eq!(
        (
            used(&result["rateLimits"]),
            by_id.as_object().map(serde_json::Map::len),
            used(&by_id["claude-code"]),
            used(&by_id["claude-code-fable"]),
        ),
        (json!(33), Some(2), json!(33), json!(40))
    );
    assert_eq!(rate_limits_result(None), json!({"rateLimits": null}));
}
