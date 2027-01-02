//! Polling and animation clocks for the shell event loop.

use crate::app_shell::BACKEND_ACTION_POLL_INTERVAL;
use std::time::Duration;
use tokio::time::Instant;
use tokio::time::Interval;
use tokio::time::MissedTickBehavior;

pub(super) const STATUS_SPINNER_FRAME_INTERVAL: Duration = Duration::from_millis(120);
const AGENT_HISTORY_POLL_INTERVAL: Duration = Duration::from_millis(50);
const AUTOMATIC_RECAP_POLL_INTERVAL: Duration = Duration::from_secs(/*secs*/ 1);
const EFFECT_FRAME_INTERVAL: Duration = Duration::from_millis(/*millis*/ 40);
const PROJECT_POLL_INTERVAL: Duration = Duration::from_secs(/*secs*/ 8);
const RATE_LIMITS_REFRESH_INTERVAL: Duration = Duration::from_secs(/*secs*/ 60);
const TURN_TIMER_REFRESH_INTERVAL: Duration = Duration::from_secs(/*secs*/ 1);
const WORKSPACE_STATUS_POLL_INTERVAL: Duration = Duration::from_secs(/*secs*/ 5);

/// One independent clock per kind of periodic event-loop work.
///
/// Every clock skips missed ticks, so a slow handler never causes a burst of catch-up work.
pub(super) struct EventLoopTimers {
    pub(super) agent_history: Interval,
    pub(super) automatic_recap: Interval,
    pub(super) backend_actions: Interval,
    pub(super) effects: Interval,
    pub(super) projects: Interval,
    pub(super) rate_limits: Interval,
    pub(super) status_spinner: Interval,
    pub(super) turn_timer: Interval,
    pub(super) workspace_status: Interval,
}

impl EventLoopTimers {
    /// Starts every clock.
    ///
    /// The initial dashboard hydration already requested rate limits and workspace status, and a
    /// turn's elapsed time has nothing new to show yet, so those clocks wait a full period first.
    pub(super) fn start() -> Self {
        Self {
            agent_history: ticking_now(AGENT_HISTORY_POLL_INTERVAL),
            automatic_recap: ticking_now(AUTOMATIC_RECAP_POLL_INTERVAL),
            backend_actions: ticking_now(BACKEND_ACTION_POLL_INTERVAL),
            effects: ticking_now(EFFECT_FRAME_INTERVAL),
            projects: ticking_now(PROJECT_POLL_INTERVAL),
            rate_limits: ticking_after_one_period(RATE_LIMITS_REFRESH_INTERVAL),
            status_spinner: ticking_now(STATUS_SPINNER_FRAME_INTERVAL),
            turn_timer: ticking_after_one_period(TURN_TIMER_REFRESH_INTERVAL),
            workspace_status: ticking_after_one_period(WORKSPACE_STATUS_POLL_INTERVAL),
        }
    }
}

/// A clock whose first tick is immediate.
pub(super) fn ticking_now(period: Duration) -> Interval {
    ticking_from(Instant::now(), period)
}

fn ticking_after_one_period(period: Duration) -> Interval {
    ticking_from(Instant::now() + period, period)
}

fn ticking_from(start: Instant, period: Duration) -> Interval {
    let mut interval = tokio::time::interval_at(start, period);
    interval.set_missed_tick_behavior(MissedTickBehavior::Skip);
    interval
}

#[cfg(test)]
#[path = "timers_tests.rs"]
mod tests;
