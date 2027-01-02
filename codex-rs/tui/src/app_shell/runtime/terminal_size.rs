//! Decides when the shell reports the terminal size to telemetry.

use crate::app_shell::backend::AppShellBackend;
use crate::legacy_core::config::Config;
use crate::terminal_size_telemetry;
use crate::terminal_size_telemetry::LaunchTags;
use codex_protocol::ThreadId;
use ratatui::layout::Size;
use std::io;
use std::time::Duration;
use tokio::time::Instant;

const TERMINAL_RESIZE_SETTLE_DELAY: Duration = Duration::from_secs(/*secs*/ 15);

type SizeTags = [(&'static str, &'static str); 2];

/// Describes how this launch reaches its backend, or returns no tags when metrics are off.
pub(super) fn launch_tags<S: AppShellBackend>(config: &Config, app_server: &S) -> LaunchTags {
    if !terminal_size_telemetry::enabled(config) {
        return Vec::new();
    }
    let backend = if app_server.uses_embedded_app_server() {
        "in_process"
    } else if app_server.uses_remote_workspace() {
        "remote"
    } else {
        "local_daemon"
    };
    vec![("backend", backend)]
}

/// Reports the terminal size once per turn, and after a resize once the new size has settled in a
/// different size bucket.
///
/// The configuration can change while the shell runs, so each call checks it again.
#[derive(Debug, PartialEq, Eq)]
pub(super) struct TerminalSizeObserver {
    launch_tags: LaunchTags,
    last_size: Size,
    last_turn: Option<(ThreadId, String)>,
    settled_tags: SizeTags,
    pending_resize: Option<PendingResize>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct PendingResize {
    size: Size,
    settles_at: Instant,
}

impl PendingResize {
    fn starting_now(size: Size) -> Self {
        Self {
            size,
            settles_at: Instant::now() + TERMINAL_RESIZE_SETTLE_DELAY,
        }
    }
}

impl TerminalSizeObserver {
    pub(super) fn new(launch_tags: LaunchTags, size: Size) -> Self {
        Self {
            launch_tags,
            last_size: size,
            last_turn: None,
            settled_tags: terminal_size_telemetry::tags(size),
            pending_resize: None,
        }
    }

    /// Notes the size for this pass of the event loop and reports it if a new turn is running.
    pub(super) fn observe(
        &mut self,
        config: &Config,
        size: Size,
        thread_id: ThreadId,
        active_turn_id: Option<&str>,
    ) {
        let resized = std::mem::replace(&mut self.last_size, size) != size;
        if !self.reports(config) {
            self.pending_resize = None;
            self.settled_tags = terminal_size_telemetry::tags(size);
            return;
        }
        if resized {
            self.pending_resize = Some(PendingResize::starting_now(size));
        }
        if let Some(turn_id) = active_turn_id
            && self
                .last_turn
                .as_ref()
                .is_none_or(|(thread, turn)| *thread != thread_id || turn != turn_id)
        {
            terminal_size_telemetry::record(&self.launch_tags, config, "turn_start", size);
            self.last_turn = Some((thread_id, turn_id.to_string()));
        }
    }

    /// Whether a resize still has to settle, which needs regular [`Self::settle`] calls.
    pub(super) fn is_settling(&self) -> bool {
        self.pending_resize.is_some()
    }

    /// Finishes a resize whose settle delay has passed.
    ///
    /// `current_size` is read only then. A size that changed again restarts the delay.
    ///
    /// # Errors
    ///
    /// Returns the error from `current_size`.
    pub(super) fn settle(
        &mut self,
        config: &Config,
        current_size: impl FnOnce() -> io::Result<Size>,
    ) -> io::Result<()> {
        let Some(pending) = self.pending_resize else {
            return Ok(());
        };
        if Instant::now() < pending.settles_at {
            return Ok(());
        }
        let size = current_size()?;
        if size != pending.size {
            self.pending_resize = Some(PendingResize::starting_now(size));
            return Ok(());
        }
        let tags = terminal_size_telemetry::tags(size);
        if tags != self.settled_tags && self.reports(config) {
            terminal_size_telemetry::record(&self.launch_tags, config, "resize", size);
        }
        self.settled_tags = tags;
        self.pending_resize = None;
        Ok(())
    }

    fn reports(&self, config: &Config) -> bool {
        !self.launch_tags.is_empty() && terminal_size_telemetry::enabled(config)
    }
}

#[cfg(test)]
#[path = "terminal_size_tests.rs"]
mod tests;
