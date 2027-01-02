use super::*;
use azel_antigravity_bridge::ANTIGRAVITY_LIMIT_ID;
use codex_app_server_protocol::RateLimitSnapshot;
use codex_app_server_protocol::RateLimitWindow;
use codex_app_server_protocol::ThreadUsageBreakdownGroup;
use pretty_assertions::assert_eq;

#[test]
fn account_limits_apply_when_only_antigravity_answers() {
    let antigravity = RateLimitSnapshot {
        limit_id: Some(ANTIGRAVITY_LIMIT_ID.to_string()),
        limit_name: None,
        normal_model_slug: None,
        primary: Some(RateLimitWindow {
            used_percent: 30,
            window_duration_mins: Some(300),
            resets_at: None,
        }),
        secondary: None,
        credits: None,
        individual_limit: None,
        spend_control_reached: None,
        plan_type: None,
        rate_limit_reached_type: None,
    };
    let mut shell = ShellState::snapshot_fixture();
    shell.rate_limits.clear();

    let applied = shell.record_account_limits(AccountLimitsRefresh {
        codex: None,
        claude: None,
        antigravity: Some(antigravity.clone()),
    });

    assert_eq!(
        (
            applied,
            shell.rate_limits.clone(),
            shell.session_hydration.rate_limits.loaded
        ),
        (true, vec![antigravity], true)
    );
}

#[test]
fn account_limits_stay_unloaded_when_no_harness_answers() {
    let mut shell = ShellState::snapshot_fixture();
    let limits_before = shell.rate_limits.clone();

    let applied = shell.record_account_limits(AccountLimitsRefresh {
        codex: None,
        claude: None,
        antigravity: None,
    });

    assert_eq!(
        (
            applied,
            shell.rate_limits.clone(),
            shell.session_hydration.rate_limits.loaded
        ),
        (false, limits_before, false)
    );
}

#[test]
fn transient_zero_thread_usage_preserves_positive_estimates() {
    let mut shell = ShellState::snapshot_fixture();
    shell.record_thread_usage(Some(ThreadUsage {
        native_usage_usd_micros: None,
        thread_id: shell.thread_id.to_string(),
        estimated_usage_credits_micros: 5_200_000,
        estimated_usage_usd_micros: Some(1_824_000),
        groups: Vec::new(),
    }));
    shell.record_thread_usage(Some(ThreadUsage {
        native_usage_usd_micros: None,
        thread_id: shell.thread_id.to_string(),
        estimated_usage_credits_micros: 0,
        estimated_usage_usd_micros: Some(0),
        groups: Vec::new(),
    }));

    assert_eq!(
        shell.thread_usage,
        Some(ThreadUsage {
            native_usage_usd_micros: None,
            thread_id: shell.thread_id.to_string(),
            estimated_usage_credits_micros: 5_200_000,
            estimated_usage_usd_micros: Some(1_824_000),
            groups: Vec::new(),
        })
    );
}

#[test]
fn unavailable_thread_usage_clears_the_estimate() {
    let mut shell = ShellState::snapshot_fixture();
    shell.thread_usage = Some(ThreadUsage {
        native_usage_usd_micros: None,
        thread_id: shell.thread_id.to_string(),
        estimated_usage_credits_micros: 1_000_000,
        estimated_usage_usd_micros: None,
        groups: Vec::new(),
    });

    shell.record_thread_usage(None);

    assert_eq!(shell.thread_usage, None);
}

#[test]
fn only_a_transient_zero_without_a_breakdown_keeps_the_previous_one() {
    let group = |model: &str| ThreadUsageBreakdownGroup {
        model: Some(model.to_string()),
        reasoning_effort: None,
        speed: None,
        estimated_usage_credits_micros: 1_000_000,
        net_new_input_tokens: None,
        cached_input_tokens: None,
        input_tokens: None,
        output_tokens: None,
        total_tokens: None,
    };
    let mut shell = ShellState::snapshot_fixture();
    let thread_id = shell.thread_id.to_string();
    let usage = |credits: i64, groups: Vec<ThreadUsageBreakdownGroup>| ThreadUsage {
        native_usage_usd_micros: None,
        thread_id: thread_id.clone(),
        estimated_usage_credits_micros: credits,
        estimated_usage_usd_micros: None,
        groups,
    };
    let previous = usage(/*credits*/ 1_000_000, vec![group("previous")]);

    for (reported, expected) in [
        (usage(/*credits*/ 0, Vec::new()), previous.clone()),
        (
            usage(/*credits*/ 0, vec![group("reported")]),
            usage(/*credits*/ 1_000_000, vec![group("reported")]),
        ),
        (
            usage(/*credits*/ 2_000_000, Vec::new()),
            usage(/*credits*/ 2_000_000, Vec::new()),
        ),
    ] {
        shell.thread_usage = Some(previous.clone());
        shell.record_thread_usage(Some(reported));
        assert_eq!(shell.thread_usage, Some(expected));
    }
}
