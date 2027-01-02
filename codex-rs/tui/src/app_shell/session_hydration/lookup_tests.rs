use super::*;
use color_eyre::eyre::eyre;
use pretty_assertions::assert_eq;
use std::future::pending;
use std::future::ready;
use std::time::Duration;

fn scope(generation: u64) -> LookupScope {
    LookupScope {
        generation,
        thread_id: ThreadId::from_string("01900000-0000-7000-8000-000000000001")
            .expect("valid thread ID"),
    }
}

/// Waits for the lookup in `slot` to finish without taking its answer.
async fn finish<T>(slot: &LookupSlot<T>) {
    timeout(Duration::from_secs(/*secs*/ 1), async {
        while !slot
            .running
            .as_ref()
            .is_some_and(|running| running.task.is_finished())
        {
            tokio::task::yield_now().await;
        }
    })
    .await
    .expect("lookup should finish");
}

#[tokio::test]
async fn only_answers_for_the_current_session_and_state_apply() {
    let current = scope(/*generation*/ 1);
    let other_thread = LookupScope {
        thread_id: ThreadId::from_string("01900000-0000-7000-8000-000000000002")
            .expect("valid thread ID"),
        ..current
    };
    for (asked_for, newer_state_recorded, expected) in [
        (current, false, Some("answer")),
        (current, true, None),
        (scope(/*generation*/ 0), false, None),
        (other_thread, false, None),
    ] {
        let mut slot = LookupSlot::default();
        slot.start(asked_for, ready("answer"));
        if newer_state_recorded {
            slot.supersede();
        }
        finish(&slot).await;

        assert_eq!(
            (
                slot.take_current(current, "test lookup").await,
                slot.is_running()
            ),
            (expected, false)
        );
    }
}

#[tokio::test]
async fn a_running_lookup_is_left_alone_until_it_is_replaced() {
    let current = scope(/*generation*/ 0);
    let mut slot = LookupSlot::default();
    slot.start(current, pending());
    assert_eq!(slot.take_current(current, "test lookup").await, None);
    assert!(slot.is_running());

    slot.start(current, ready("replacement"));
    finish(&slot).await;

    assert_eq!(
        slot.take_current(current, "test lookup").await,
        Some("replacement")
    );
}

#[tokio::test]
async fn a_failed_task_frees_the_slot() {
    let current = scope(/*generation*/ 0);
    let mut slot = LookupSlot::<()>::default();
    slot.start(current, async { panic!("lookup failed") });
    finish(&slot).await;

    assert_eq!(slot.take_current(current, "test lookup").await, None);
    assert!(!slot.is_running());
}

#[tokio::test]
async fn a_refresh_requested_during_a_lookup_replaces_its_answer() {
    let current = scope(/*generation*/ 0);
    let mut refreshable = RefreshableLookup::default();
    assert!(refreshable.claim());
    refreshable.lookup.start(current, ready("baseline"));
    assert!(!refreshable.claim());

    refreshable.request_refresh();
    finish(&refreshable.lookup).await;

    assert_eq!(
        refreshable
            .lookup
            .take_current(current, "test lookup")
            .await,
        None
    );
    assert!(refreshable.is_pending());
    assert!(refreshable.claim());
}

#[test]
fn a_loaded_lookup_runs_again_only_when_a_refresh_is_due() {
    let mut refreshable = RefreshableLookup::<()>::default();
    assert!(refreshable.claim());
    // Nothing was recorded, as after a failure. The next caller may try again,
    // but nothing is owed that would make the poll loop retry by itself.
    assert!(!refreshable.is_pending());
    assert!(refreshable.claim());

    refreshable.record_loaded();
    assert!(!refreshable.claim());
    refreshable.request_refresh();
    assert!(refreshable.claim());
    assert!(!refreshable.claim());
}

#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn stalled_and_failed_lookups_report_why() {
    let stalled: LookupResult<()> = with_deadline("goal lookup", pending()).await;
    let failed: LookupResult<()> =
        with_deadline("goal lookup", ready(Err(eyre!("server offline")))).await;

    assert_eq!(
        (stalled, failed),
        (
            Err("goal lookup timed out".to_string()),
            Err("server offline".to_string())
        )
    );
}
