//! Serialize startup of the warm spare and each session's Claude process.
//!
//! The first caller claims the slot. Other callers wait for the launcher to
//! finish, then check the slot again. Dropping a launcher during startup
//! releases its claim so another caller can retry after cancellation.

use crate::live::lock;
use std::sync::Mutex;
use tokio::sync::watch;

pub(crate) struct LaunchSlot<T> {
    state: Mutex<SlotState<T>>,
}

pub(crate) enum SlotState<T> {
    Empty,
    Launching(Launching),
    Ready(T),
}

/// A launch in progress, for callers that wait for it to end.
#[derive(Clone)]
pub(crate) struct Launching(watch::Receiver<bool>);

impl Launching {
    /// Waits until the launcher is dropped, whether or not it filled the slot.
    pub(crate) async fn ended(mut self) {
        // A launcher that gives up drops its sender, which also ends the wait.
        let _ = self.0.wait_for(|ended| *ended).await;
    }
}

pub(crate) enum Claim<'a, T, R> {
    Settled(R),
    Launch(Launcher<'a, T>),
}

/// The right to fill a slot. Dropping it releases whoever waits for the
/// launch, after emptying the slot if it was never filled.
pub(crate) struct Launcher<'a, T> {
    slot: &'a LaunchSlot<T>,
    ended: watch::Sender<bool>,
    filled: bool,
}

impl<T> LaunchSlot<T> {
    pub(crate) fn empty() -> Self {
        Self {
            state: Mutex::new(SlotState::Empty),
        }
    }

    /// Check for an existing result under the lock, including after each wait.
    /// Returning `None` from `settled` asks for a new launch, replacing any
    /// stale process (for example, one whose reader has exited).
    pub(crate) async fn claim<R>(
        &self,
        settled: impl Fn(Option<&T>) -> Option<R>,
    ) -> Claim<'_, T, R> {
        loop {
            let launching = {
                let mut state = lock(&self.state);
                let ready = match &*state {
                    SlotState::Ready(value) => Some(value),
                    SlotState::Empty | SlotState::Launching(_) => None,
                };
                if let Some(answer) = settled(ready) {
                    return Claim::Settled(answer);
                }
                match &*state {
                    SlotState::Launching(launching) => launching.clone(),
                    SlotState::Empty | SlotState::Ready(_) => {
                        let (ended, launching) = watch::channel(false);
                        *state = SlotState::Launching(Launching(launching));
                        return Claim::Launch(Launcher {
                            slot: self,
                            ended,
                            filled: false,
                        });
                    }
                }
            };
            launching.ended().await;
        }
    }

    /// Wait for any in-flight launch to finish.
    pub(crate) async fn launch_ended(&self) {
        loop {
            let launching = match &*lock(&self.state) {
                SlotState::Launching(launching) => launching.clone(),
                SlotState::Empty | SlotState::Ready(_) => return,
            };
            launching.ended().await;
        }
    }

    /// Fills the slot with something that is already running.
    pub(crate) fn put(&self, value: T) {
        *lock(&self.state) = SlotState::Ready(value);
    }

    /// Reads what fills the slot, without waiting for a launch.
    pub(crate) fn read<R>(&self, read: impl FnOnce(&T) -> R) -> Option<R> {
        match &*lock(&self.state) {
            SlotState::Ready(value) => Some(read(value)),
            SlotState::Empty | SlotState::Launching(_) => None,
        }
    }

    /// Empties the slot if what fills it is `wanted`.
    pub(crate) fn take_ready_if(&self, wanted: impl FnOnce(&T) -> bool) -> Option<T> {
        let mut state = lock(&self.state);
        if !matches!(&*state, SlotState::Ready(value) if wanted(value)) {
            return None;
        }
        match std::mem::replace(&mut *state, SlotState::Empty) {
            SlotState::Ready(value) => Some(value),
            SlotState::Empty | SlotState::Launching(_) => None,
        }
    }

    /// Empties the slot for good, even during a launch. The owner must refuse
    /// that launch in [`Launcher::try_fill`] and settle every later claim.
    pub(crate) fn take(&self) -> SlotState<T> {
        std::mem::replace(&mut *lock(&self.state), SlotState::Empty)
    }
}

impl<T> Launcher<'_, T> {
    /// Fills the slot and ends the launch.
    pub(crate) fn fill(mut self, value: T) {
        self.slot.put(value);
        self.filled = true;
    }

    /// Publish under the lock unless the owner refuses the process. Keep the
    /// guard alive on error so shutdown waits for the caller to clean up.
    pub(crate) fn try_fill<E>(&mut self, launched: impl FnOnce() -> Result<T, E>) -> Result<(), E> {
        let mut state = lock(&self.slot.state);
        *state = SlotState::Ready(launched()?);
        self.filled = true;
        Ok(())
    }
}

impl<T> Drop for Launcher<'_, T> {
    fn drop(&mut self) {
        if !self.filled {
            *lock(&self.slot.state) = SlotState::Empty;
        }
        let _ = self.ended.send(true);
    }
}

#[cfg(test)]
#[path = "launch_slot_tests.rs"]
mod tests;
