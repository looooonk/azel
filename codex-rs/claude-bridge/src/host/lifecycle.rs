//! Closing sessions and stopping their processes.

use super::BridgeError;
use super::ClaudeHost;
use crate::live::LiveSession;
use crate::live::lock;
use azel_claude_code::StoredSession;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::collections::hash_map::Entry;
use std::ops::Deref;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use tokio::task::JoinHandle;

/// A session held for one request. A session that was opened only for the
/// request closes again when the last such holder lets go, unless the TUI has
/// opened it in the meantime.
pub(super) struct Borrowed {
    host: ClaudeHost,
    live: Arc<LiveSession>,
}

impl Deref for Borrowed {
    type Target = Arc<LiveSession>;

    fn deref(&self) -> &Self::Target {
        &self.live
    }
}

impl Drop for Borrowed {
    fn drop(&mut self) {
        {
            // Decided under the sessions lock, which `borrow` and
            // `resume_thread` take before they claim the session.
            let mut sessions = lock(&self.host.inner.sessions);
            let mut borrowed = lock(&self.live.borrowed);
            let Some(holders) = borrowed.as_mut() else {
                return;
            };
            *holders = holders.saturating_sub(1);
            if *holders > 0 {
                return;
            }
            if sessions
                .get(&self.live.id)
                .is_some_and(|open| Arc::ptr_eq(open, &self.live))
            {
                sessions.remove(&self.live.id);
            }
        }
        self.host.stop(&self.live);
    }
}

impl ClaudeHost {
    /// Closes a session the TUI no longer shows, which stops its process. A
    /// session with a turn running closes once that turn and the messages
    /// queued behind it are done, and a later resume starts a new process.
    pub async fn close(&self, thread_id: &str) {
        let live = {
            let sessions = lock(&self.inner.sessions);
            let Some(live) = sessions.get(thread_id) else {
                return;
            };
            if live.closing.swap(true, Ordering::AcqRel) {
                return;
            }
            live.clone()
        };
        if self.finish_close_if_idle(&live) {
            return;
        }
        let host = self.clone();
        tokio::spawn(async move {
            while live.idle_while_closing().await {
                if host.finish_close_if_idle(&live) {
                    break;
                }
            }
        });
    }

    /// Releases a saved session immediately if nothing still depends on its process.
    /// Unsent drafts and sessions with background work remain available to the client.
    pub fn release_idle(&self, thread_id: &str) -> bool {
        if self.thread_settings(thread_id).is_none() {
            return true;
        }
        if !self.has_saved_session(thread_id) {
            return false;
        }
        let live = {
            let mut sessions = lock(&self.inner.sessions);
            let Some(live) = sessions.get(thread_id).cloned() else {
                return true;
            };
            if lock(&live.shared).translator.has_unfinished_work() || lock(&live.borrowed).is_some()
            {
                return false;
            }
            sessions.remove(thread_id);
            live
        };
        self.stop(&live);
        true
    }

    /// Stops every process Azel started and waits for each to exit, so
    /// Claude Code finishes writing its transcripts before Azel quits.
    pub async fn shutdown(&self) {
        let sessions: Vec<_> = lock(&self.inner.sessions)
            .drain()
            .map(|(_, live)| live)
            .collect();
        let mut exiting: Vec<JoinHandle<()>> =
            sessions.iter().filter_map(|live| live.stop()).collect();
        exiting.append(&mut lock(&self.inner.exiting));
        self.stop_spare(/*number*/ None).await;
        for process in exiting {
            // A reader that panicked has nothing left to wait for.
            let _ = process.await;
        }
    }

    /// Holds a session for one request: the open one, or a stored one opened
    /// for as long as the request takes.
    pub(super) fn borrow(&self, thread_id: &str) -> Result<Borrowed, BridgeError> {
        let held = |live: &Arc<LiveSession>| {
            if let Some(holders) = lock(&live.borrowed).as_mut() {
                *holders += 1;
            }
            Borrowed {
                host: self.clone(),
                live: live.clone(),
            }
        };
        if let Some(live) = lock(&self.inner.sessions).get(thread_id) {
            return Ok(held(live));
        }
        let unknown = || BridgeError::UnknownSession(thread_id.to_string());
        let transcript = self.transcript(thread_id).ok_or_else(unknown)?;
        let cwd = StoredSession::read(transcript)?
            .cwd
            .and_then(|cwd| AbsolutePathBuf::try_from(cwd).ok())
            .ok_or_else(unknown)?;
        let opened = self.stored_session(thread_id, cwd, crate::ThreadSettings::default());
        *lock(&opened.borrowed) = Some(0);
        let mut sessions = lock(&self.inner.sessions);
        Ok(match sessions.entry(thread_id.to_string()) {
            // Someone else opened it while the transcript was being read.
            Entry::Occupied(open) => held(open.get()),
            Entry::Vacant(vacant) => held(vacant.insert(Arc::new(opened))),
        })
    }

    /// Rechecks the close request under the same lock that protects a resume.
    /// Returns false if the waiter should wait for another turn to finish.
    fn finish_close_if_idle(&self, live: &Arc<LiveSession>) -> bool {
        {
            let mut sessions = lock(&self.inner.sessions);
            if !live.closing.load(Ordering::Acquire)
                || !sessions
                    .get(&live.id)
                    .is_some_and(|open| Arc::ptr_eq(open, live))
            {
                return true;
            }
            let state = lock(&live.shared);
            if state.translator.is_busy() {
                return false;
            }
            live.closing.store(false, Ordering::Release);
            // After a child exits its queued input can only be recovered
            // from this handle. Leave it available when the user returns.
            if state.translator.queued().next().is_some() {
                return true;
            }
            sessions.remove(&live.id);
        }
        self.stop(live);
        true
    }

    /// Stops a session's process without waiting for it. `shutdown` waits
    /// for the processes that are still exiting when Azel quits.
    fn stop(&self, live: &LiveSession) {
        let Some(process) = live.stop() else {
            return;
        };
        let mut exiting = lock(&self.inner.exiting);
        exiting.retain(|process| !process.is_finished());
        exiting.push(process);
    }
}

#[cfg(test)]
#[path = "lifecycle_tests.rs"]
mod tests;
