use super::*;
use crate::app_shell::ShellState;
use crate::app_shell::session_hydration::SESSION_HYDRATION_LOOKUP_TIMEOUT;
use azel_antigravity_bridge::ANTIGRAVITY_LIMIT_ID;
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

fn antigravity_limits(used_percent: i32) -> Vec<RateLimitSnapshot> {
    vec![
        limits(Some(ANTIGRAVITY_LIMIT_ID), used_percent),
        limits(Some("antigravity-claude-and-gpt"), 0),
    ]
}

fn refresh(
    codex: Option<GetAccountRateLimitsResponse>,
    claude: Option<RateLimitSnapshot>,
    antigravity: Option<Vec<RateLimitSnapshot>>,
) -> AccountLimitsRefresh {
    AccountLimitsRefresh {
        codex,
        claude,
        antigravity,
    }
}

#[tokio::test]
async fn a_failed_codex_lookup_still_reports_the_other_harnesses() {
    let refresh_result = AccountLimitsRefresh::gather(
        ready(Err(eyre!("not signed in"))),
        ready(Some(claude_limits(30))),
        ready(Some(antigravity_limits(12))),
        HARNESS_ANSWER_BUDGET,
    )
    .await;

    assert_eq!(
        refresh_result,
        refresh(
            /*codex*/ None,
            Some(claude_limits(30)),
            Some(antigravity_limits(12))
        )
    );
}

#[tokio::test(start_paused = true)]
async fn a_stalled_harness_costs_only_its_own_answer() {
    // The shell abandons a refresh at its lookup deadline, so every answer
    // has to be in before then.
    async fn within_deadline(
        refresh: impl Future<Output = AccountLimitsRefresh>,
    ) -> Option<AccountLimitsRefresh> {
        tokio::time::timeout(SESSION_HYDRATION_LOOKUP_TIMEOUT, refresh)
            .await
            .ok()
    }
    let claude_stalled = within_deadline(AccountLimitsRefresh::gather(
        ready(Ok(codex_response(20))),
        pending(),
        ready(Some(antigravity_limits(12))),
        HARNESS_ANSWER_BUDGET,
    ))
    .await;
    let codex_stalled = within_deadline(AccountLimitsRefresh::gather(
        pending(),
        ready(Some(claude_limits(30))),
        ready(None),
        HARNESS_ANSWER_BUDGET,
    ))
    .await;
    let antigravity_stalled = within_deadline(AccountLimitsRefresh::gather(
        ready(Ok(codex_response(20))),
        ready(None),
        pending(),
        HARNESS_ANSWER_BUDGET,
    ))
    .await;
    let all_stalled = within_deadline(AccountLimitsRefresh::gather(
        pending(),
        pending(),
        pending(),
        HARNESS_ANSWER_BUDGET,
    ))
    .await;

    assert_eq!(
        (
            claude_stalled,
            codex_stalled,
            antigravity_stalled,
            all_stalled
        ),
        (
            Some(refresh(
                Some(codex_response(20)),
                /*claude*/ None,
                Some(antigravity_limits(12)),
            )),
            Some(refresh(
                /*codex*/ None,
                Some(claude_limits(30)),
                /*antigravity*/ None,
            )),
            Some(refresh(
                Some(codex_response(20)),
                /*claude*/ None,
                /*antigravity*/ None,
            )),
            Some(refresh(
                /*codex*/ None, /*claude*/ None, /*antigravity*/ None,
            )),
        )
    );
}

#[test]
fn a_harness_that_did_not_answer_keeps_its_known_limits() {
    let known = || {
        let mut known = vec![codex_limits(20), claude_limits(10)];
        known.extend(antigravity_limits(5));
        known
    };
    let expected = |codex, claude, antigravity| {
        let mut expected = vec![codex_limits(codex), claude_limits(claude)];
        expected.extend(antigravity_limits(antigravity));
        expected
    };

    let mut without_codex = known();
    refresh(
        /*codex*/ None,
        Some(claude_limits(30)),
        Some(antigravity_limits(15)),
    )
    .merge_into(&mut without_codex);

    let mut without_claude = known();
    refresh(
        Some(codex_response(50)),
        /*claude*/ None,
        Some(antigravity_limits(15)),
    )
    .merge_into(&mut without_claude);

    let mut without_antigravity = known();
    refresh(
        Some(codex_response(50)),
        Some(claude_limits(30)),
        /*antigravity*/ None,
    )
    .merge_into(&mut without_antigravity);

    assert_eq!(
        (without_codex, without_claude, without_antigravity),
        (
            expected(20, 30, 15),
            expected(50, 10, 15),
            expected(50, 30, 5),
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
    known.extend(antigravity_limits(5));
    let mut response = codex_response(25);
    response.rate_limits_by_limit_id =
        Some(HashMap::from([("codex".to_string(), codex_limits(25))]));

    refresh(
        Some(response),
        Some(claude_limits(15)),
        Some(vec![limits(Some(ANTIGRAVITY_LIMIT_ID), 8)]),
    )
    .merge_into(&mut known);

    assert_eq!(
        known,
        vec![
            codex_limits(25),
            claude_limits(15),
            limits(Some(ANTIGRAVITY_LIMIT_ID), 8),
        ]
    );
}

#[test]
fn codex_limits_stay_ahead_of_the_bridged_harnesses() {
    let mut known = antigravity_limits(5);
    known.push(claude_limits(10));
    refresh(
        Some(codex_response(20)),
        /*claude*/ None,
        /*antigravity*/ None,
    )
    .merge_into(&mut known);

    let mut expected = vec![codex_limits(20), claude_limits(10)];
    expected.extend(antigravity_limits(5));
    assert_eq!(known, expected);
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

#[test]
fn an_update_without_a_limit_id_never_lands_on_antigravity_limits() {
    let mut shell = ShellState::snapshot_fixture();
    shell.rate_limits = antigravity_limits(5);

    shell.apply_rate_limit_update(limits(/*limit_id*/ None, 70));

    let mut expected = vec![limits(/*limit_id*/ None, 70)];
    expected.extend(antigravity_limits(5));
    assert_eq!(shell.rate_limits, expected);
}

#[test]
fn every_antigravity_group_reaches_the_dashboard() {
    let mut shell = ShellState::snapshot_fixture();
    shell.rate_limits = vec![codex_limits(20), claude_limits(10)];

    for group in antigravity_limits(5) {
        shell.apply_rate_limit_update(group);
    }
    shell.apply_rate_limit_update(limits(Some(ANTIGRAVITY_LIMIT_ID), 9));

    let mut expected = vec![codex_limits(20), claude_limits(10)];
    expected.extend(antigravity_limits(9));
    assert_eq!(shell.rate_limits, expected);
}
