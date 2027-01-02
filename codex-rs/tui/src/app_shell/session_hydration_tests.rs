use super::*;
use pretty_assertions::assert_eq;
use std::future::pending;

#[tokio::test]
async fn an_interrupted_account_refresh_stays_due_after_a_session_change() {
    let mut shell = ShellState::snapshot_fixture();
    shell.session_hydration.rate_limits.record_loaded();
    shell.invalidate_session_hydration();
    assert!(!shell.session_hydration.rate_limits.is_pending());

    let scope = shell.lookup_scope();
    shell
        .session_hydration
        .rate_limits
        .lookup
        .start(scope, pending());
    shell.invalidate_session_hydration();

    let rate_limits = &shell.session_hydration.rate_limits;
    assert_eq!(
        (rate_limits.lookup.is_running(), rate_limits.refresh_due),
        (false, true)
    );
}

#[tokio::test]
async fn a_reverted_session_lookup_goes_stale_only_while_it_runs() {
    let mut shell = ShellState::snapshot_fixture();
    shell.mark_thread_revert_hydration_stale();
    assert_eq!(shell.session_hydration.thread_revert.revision(), 0);

    let scope = shell.lookup_scope();
    shell
        .session_hydration
        .thread_revert
        .start(scope, pending());
    assert!(shell.is_thread_revert_hydrating());
    shell.mark_thread_revert_hydration_stale();

    assert_eq!(shell.session_hydration.thread_revert.revision(), 1);
}
