use super::*;
use crate::app_shell::ShellState;
use crate::app_shell::session_hydration::SESSION_HYDRATION_LOOKUP_TIMEOUT;
use codex_app_server_protocol::RateLimitWindow;
use color_eyre::eyre::eyre;
use pretty_assertions::assert_eq;
use std::collections::HashMap;
use std::future::pending;
use std::future::ready;

fn limits(limit_id: Option<&str>, used_percent: i32) -> RateLimitSnapshot {
    RateLimitSnapshot {
        limit_id: limit_id.map(str::to_string),
        limit_name: None,
        normal_model_slug: None,
        primary: Some(RateLimitWindow {
            used_percent,
            window_duration_mins: Some(300),
            resets_at: None,
        }),
        secondary: None,
        credits: None,
        individual_limit: None,
        spend_control_reached: None,
        plan_type: None,
        rate_limit_reached_type: None,
    }
}

fn codex_limits(used_percent: i32) -> RateLimitSnapshot {
    limits(Some("codex"), used_percent)
}

fn claude_limits(used_percent: i32) -> RateLimitSnapshot {
    limits(Some(CLAUDE_LIMIT_ID), used_percent)
}

fn codex_response(used_percent: i32) -> GetAccountRateLimitsResponse {
    GetAccountRateLimitsResponse {
        rate_limits: codex_limits(used_percent),
        ordinary_usage_allowed: None,
        rate_limits_by_limit_id: None,
        rate_limit_reset_credits: None,
        account_id: None,
        rate_limit_upsell: None,
    }
}

#[tokio::test]
async fn a_failed_codex_lookup_still_reports_claude_limits() {
    let refresh = AccountLimitsRefresh::gather(
        ready(Err(eyre!("not signed in"))),
        ready(Some(claude_limits(30))),
        HARNESS_ANSWER_BUDGET,
    )
    .await;

    assert_eq!(
        refresh,
        AccountLimitsRefresh {
            codex: None,
            claude: Some(claude_limits(30)),
        }
    );
}

#[tokio::test(start_paused = true)]
async fn a_stalled_harness_costs_only_its_own_answer() {
    // The shell abandons a refresh at its lookup deadline, so every answer
    // has to be in before then.
    let claude_stalled = tokio::time::timeout(
        SESSION_HYDRATION_LOOKUP_TIMEOUT,
        AccountLimitsRefresh::gather(
            ready(Ok(codex_response(20))),
            pending(),
            HARNESS_ANSWER_BUDGET,
        ),
    )
    .await
    .ok();
    let codex_stalled = tokio::time::timeout(
        SESSION_HYDRATION_LOOKUP_TIMEOUT,
        AccountLimitsRefresh::gather(
            pending(),
            ready(Some(claude_limits(30))),
            HARNESS_ANSWER_BUDGET,
        ),
    )
    .await
    .ok();
    let both_stalled = tokio::time::timeout(
        SESSION_HYDRATION_LOOKUP_TIMEOUT,
        AccountLimitsRefresh::gather(pending(), pending(), HARNESS_ANSWER_BUDGET),
    )
    .await
    .ok();

    assert_eq!(
        (claude_stalled, codex_stalled, both_stalled),
        (
            Some(AccountLimitsRefresh {
                codex: Some(codex_response(20)),
                claude: None,
            }),
            Some(AccountLimitsRefresh {
                codex: None,
                claude: Some(claude_limits(30)),
            }),
            Some(AccountLimitsRefresh {
                codex: None,
                claude: None,
            }),
        )
    );
}

#[test]
fn a_harness_that_did_not_answer_keeps_its_known_limits() {
    let mut without_codex = vec![codex_limits(20), claude_limits(10)];
    AccountLimitsRefresh {
        codex: None,
        claude: Some(claude_limits(30)),
    }
    .merge_into(&mut without_codex);

    let mut without_claude = vec![codex_limits(20), claude_limits(10)];
    AccountLimitsRefresh {
        codex: Some(codex_response(50)),
        claude: None,
    }
    .merge_into(&mut without_claude);

    assert_eq!(
        (without_codex, without_claude),
        (
            vec![codex_limits(20), claude_limits(30)],
            vec![codex_limits(50), claude_limits(10)],
        )
    );
}

#[test]
fn a_harness_that_answered_drops_limits_it_no_longer_reports() {
    let mut known = vec![
        codex_limits(20),
        limits(Some("codex-extra"), 90),
        claude_limits(10),
    ];
    let mut response = codex_response(25);
    response.rate_limits_by_limit_id =
        Some(HashMap::from([("codex".to_string(), codex_limits(25))]));

    AccountLimitsRefresh {
        codex: Some(response),
        claude: Some(claude_limits(15)),
    }
    .merge_into(&mut known);

    assert_eq!(known, vec![codex_limits(25), claude_limits(15)]);
}

#[test]
fn codex_limits_stay_ahead_of_claude_limits() {
    let mut known = vec![claude_limits(10)];
    AccountLimitsRefresh {
        codex: Some(codex_response(20)),
        claude: None,
    }
    .merge_into(&mut known);

    assert_eq!(known, vec![codex_limits(20), claude_limits(10)]);
}

#[test]
fn claude_model_limits_stay_off_the_dashboard() {
    let mut shell = ShellState::snapshot_fixture();
    shell.rate_limits = vec![claude_limits(10)];

    shell.apply_rate_limit_update(limits(Some("claude-code-fable"), 40));

    assert_eq!(shell.rate_limits, vec![claude_limits(10)]);
}

#[test]
fn an_update_without_a_limit_id_never_lands_on_claude_limits() {
    let mut shell = ShellState::snapshot_fixture();
    shell.rate_limits = vec![claude_limits(10)];

    shell.apply_rate_limit_update(limits(/*limit_id*/ None, 70));
    shell.apply_rate_limit_update(limits(/*limit_id*/ None, 80));

    assert_eq!(
        shell.rate_limits,
        vec![limits(/*limit_id*/ None, 80), claude_limits(10)]
    );
}
