//! Background lookups and the rules for whether their answers still apply.
//!
//! A lookup reads server or workspace state without blocking the event loop, so
//! the shell can change before the answer arrives. An answer applies only while
//! the shell still shows the session it was asked for, and only if nothing newer
//! was recorded or requested in the meantime.

use super::SESSION_HYDRATION_LOOKUP_TIMEOUT;
use codex_protocol::ThreadId;
use std::future::Future;
use tokio::task::JoinError;
use tokio::task::JoinHandle;
use tokio::time::timeout;

pub(super) type LookupResult<T> = std::result::Result<T, String>;

/// The session a lookup was started for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct LookupScope {
    pub(super) generation: u64,
    pub(super) thread_id: ThreadId,
}

/// An answer, with what the shell looked like when it was requested.
pub(super) struct FinishedLookup<T> {
    pub(super) scope: LookupScope,
    pub(super) revision: u64,
    pub(super) value: T,
}

/// One kind of lookup. At most one runs at a time.
pub(super) struct LookupSlot<T> {
    revision: u64,
    running: Option<RunningLookup<T>>,
}

/// A lookup's task, with what the shell looked like when it started.
struct RunningLookup<T> {
    scope: LookupScope,
    revision: u64,
    task: JoinHandle<T>,
}

impl<T> Default for LookupSlot<T> {
    fn default() -> Self {
        Self {
            revision: 0,
            running: None,
        }
    }
}

impl<T> LookupSlot<T> {
    pub(super) fn is_running(&self) -> bool {
        self.running.is_some()
    }

    pub(super) fn revision(&self) -> u64 {
        self.revision
    }

    /// Makes the answer of any lookup already running stale.
    pub(super) fn supersede(&mut self) {
        self.revision = self.revision.wrapping_add(1);
    }

    pub(super) fn cancel(&mut self) {
        if let Some(running) = self.running.take() {
            running.task.abort();
        }
    }

    /// Runs `lookup` in the background in place of any earlier one.
    pub(super) fn start(
        &mut self,
        scope: LookupScope,
        lookup: impl Future<Output = T> + Send + 'static,
    ) where
        T: Send + 'static,
    {
        self.cancel();
        self.running = Some(RunningLookup {
            scope,
            revision: self.revision,
            task: tokio::spawn(lookup),
        });
    }

    /// Takes the outcome of a finished lookup, stale or not. Returns `None`
    /// while the lookup is running and when there is none.
    pub(super) async fn take_finished(
        &mut self,
    ) -> Option<std::result::Result<FinishedLookup<T>, JoinError>> {
        let RunningLookup {
            scope,
            revision,
            task,
        } = self.running.take_if(|running| running.task.is_finished())?;
        Some(task.await.map(|value| FinishedLookup {
            scope,
            revision,
            value,
        }))
    }

    /// Takes a finished answer, dropping it if it is stale. A task that failed
    /// is logged under `name` and leaves the slot free for another lookup.
    pub(super) async fn take_current(
        &mut self,
        scope: LookupScope,
        name: &'static str,
    ) -> Option<T> {
        let lookup = match self.take_finished().await? {
            Ok(lookup) => lookup,
            Err(err) => {
                if !err.is_cancelled() {
                    tracing::warn!(%err, "{name} task failed");
                }
                return None;
            }
        };
        (lookup.scope == scope && lookup.revision == self.revision).then_some(lookup.value)
    }
}

/// A lookup that runs until it succeeds once, then only when a refresh is due.
pub(super) struct RefreshableLookup<T> {
    pub(super) lookup: LookupSlot<T>,
    pub(super) loaded: bool,
    pub(super) refresh_due: bool,
}

impl<T> Default for RefreshableLookup<T> {
    fn default() -> Self {
        Self {
            lookup: LookupSlot::default(),
            loaded: false,
            refresh_due: false,
        }
    }
}

impl<T> RefreshableLookup<T> {
    /// Returns whether the caller should start the lookup now, and if so counts
    /// any refresh that was due as handled.
    pub(super) fn claim(&mut self) -> bool {
        if self.lookup.is_running() || (self.loaded && !self.refresh_due) {
            return false;
        }
        self.refresh_due = false;
        true
    }

    /// Asks for a new answer, making one already on its way stale.
    pub(super) fn request_refresh(&mut self) {
        self.refresh_due = true;
        self.lookup.supersede();
    }

    /// Notes that the shell now holds a current answer.
    pub(super) fn record_loaded(&mut self) {
        self.loaded = true;
        self.refresh_due = false;
        self.lookup.supersede();
    }

    pub(super) fn is_pending(&self) -> bool {
        self.lookup.is_running() || self.refresh_due
    }
}

/// Waits for `lookup` up to the shared deadline, using `name` to report a timeout.
///
/// This must stay an `async fn`. `timeout` fixes its deadline when it is called,
/// and the wait for the task to be scheduled should not count against the lookup.
pub(super) async fn with_deadline<T>(
    name: &'static str,
    lookup: impl Future<Output = color_eyre::Result<T>>,
) -> LookupResult<T> {
    match timeout(SESSION_HYDRATION_LOOKUP_TIMEOUT, lookup).await {
        Ok(Ok(value)) => Ok(value),
        Ok(Err(err)) => Err(err.to_string()),
        Err(_) => Err(format!("{name} timed out")),
    }
}

#[cfg(test)]
#[path = "lookup_tests.rs"]
mod tests;
