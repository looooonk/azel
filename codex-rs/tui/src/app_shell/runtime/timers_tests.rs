use super::*;
use futures::FutureExt;
use pretty_assertions::assert_eq;

/// Names the clocks that have a tick ready, consuming those ticks.
fn ready(timers: &mut EventLoopTimers) -> Vec<&'static str> {
    [
        ("agent_history", &mut timers.agent_history),
        ("automatic_recap", &mut timers.automatic_recap),
        ("backend_actions", &mut timers.backend_actions),
        ("effects", &mut timers.effects),
        ("projects", &mut timers.projects),
        ("rate_limits", &mut timers.rate_limits),
        ("status_spinner", &mut timers.status_spinner),
        ("turn_timer", &mut timers.turn_timer),
        ("workspace_status", &mut timers.workspace_status),
    ]
    .into_iter()
    .filter_map(|(name, timer)| timer.tick().now_or_never().map(|_| name))
    .collect()
}

#[tokio::test(start_paused = true)]
async fn refreshes_covered_by_startup_hydration_wait_a_full_period() {
    let mut timers = EventLoopTimers::start();

    assert_eq!(
        ready(&mut timers),
        vec![
            "agent_history",
            "automatic_recap",
            "backend_actions",
            "effects",
            "projects",
            "status_spinner",
        ]
    );
    assert_eq!(ready(&mut timers), Vec::<&str>::new());

    tokio::time::advance(WORKSPACE_STATUS_POLL_INTERVAL).await;
    assert_eq!(
        ready(&mut timers),
        vec![
            "agent_history",
            "automatic_recap",
            "backend_actions",
            "effects",
            "status_spinner",
            "turn_timer",
            "workspace_status",
        ]
    );
}

#[tokio::test(start_paused = true)]
async fn a_stalled_event_loop_gets_one_tick_per_clock() {
    let mut timers = EventLoopTimers::start();
    tokio::time::advance(RATE_LIMITS_REFRESH_INTERVAL * 3).await;

    assert_eq!(ready(&mut timers).len(), 9);
    assert_eq!(ready(&mut timers), Vec::<&str>::new());
}
