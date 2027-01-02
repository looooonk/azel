use super::*;
use pretty_assertions::assert_eq;
use std::future::Future;
use std::pin::Pin;
use std::pin::pin;
use std::task::Context;
use std::task::Waker;

/// Settles a claim with whatever the slot holds.
fn held(ready: Option<&u32>) -> Option<u32> {
    ready.copied()
}

async fn launch(slot: &LaunchSlot<u32>) -> Launcher<'_, u32> {
    match slot.claim(held).await {
        Claim::Launch(launcher) => launcher,
        Claim::Settled(value) => panic!("the slot already holds {value}"),
    }
}

/// Poll once so the next assertion cannot pass just because an executor
/// hasn't started the waiting task yet.
fn assert_waiting(future: Pin<&mut impl Future>) {
    assert!(
        future
            .poll(&mut Context::from_waker(Waker::noop()))
            .is_pending()
    );
}

#[tokio::test]
async fn callers_wait_for_a_launch_and_share_what_it_fills() {
    let slot = LaunchSlot::empty();
    let launcher = launch(&slot).await;
    let mut first = pin!(slot.claim(held));
    let mut second = pin!(slot.claim(held));
    assert_waiting(first.as_mut());
    assert_waiting(second.as_mut());

    launcher.fill(7);
    assert!(matches!(first.await, Claim::Settled(7)));
    assert!(matches!(second.await, Claim::Settled(7)));
}

#[tokio::test]
async fn an_abandoned_launch_passes_to_a_caller_that_waited() {
    let slot = LaunchSlot::empty();
    let launcher = launch(&slot).await;
    let mut waiting = pin!(slot.claim(held));
    assert_waiting(waiting.as_mut());

    drop(launcher);
    let Claim::Launch(next) = waiting.await else {
        panic!("a cancelled launch left a result");
    };
    next.fill(9);
    assert_eq!(slot.read(|value| *value), Some(9));
}

#[tokio::test]
async fn content_that_does_not_settle_a_claim_is_replaced() {
    let slot = LaunchSlot::empty();
    slot.put(1);
    let claim = slot.claim(|ready| held(ready).filter(|value| *value > 1));
    let Claim::Launch(launcher) = claim.await else {
        panic!("stale content settled the claim");
    };
    assert_eq!(slot.read(|value| *value), None);

    launcher.fill(2);
    assert_eq!(slot.read(|value| *value), Some(2));
}

/// Closing a session waits for a process that was still starting to exit,
/// which its launcher sees to after the slot refused it.
#[tokio::test]
async fn a_refused_launch_ends_only_once_its_launcher_is_dropped() {
    let slot = LaunchSlot::empty();
    let mut launcher = launch(&slot).await;
    let SlotState::Launching(launching) = slot.take() else {
        panic!("no launch in progress");
    };
    let mut closing = pin!(launching.ended());

    assert_eq!(launcher.try_fill(|| Err("closed")), Err("closed"));
    assert_waiting(closing.as_mut());

    drop(launcher);
    closing.await;
    assert_eq!(slot.read(|value| *value), None);
}

#[test]
fn only_wanted_content_is_taken() {
    let slot = LaunchSlot::empty();
    slot.put(1);
    assert_eq!(slot.take_ready_if(|value| *value == 2), None);
    assert_eq!(slot.take_ready_if(|value| *value == 1), Some(1));
    assert_eq!(slot.take_ready_if(|_| true), None);
}
