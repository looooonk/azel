//! Stored Claude Code sessions that `azel resume` and `azel fork` can reopen.
//!
//! Codex's app-server only knows Codex threads, so the startup lookups ask
//! Claude Code's own store here. Nothing in this module starts a `claude`
//! process.

use crate::legacy_core::config::Config;
use crate::resume_picker::SessionTarget;
use crate::session_archive_commands::name_lookup::display_label;
use azel_claude_bridge::ClaudeHost;
use codex_app_server_protocol::Thread;
use codex_protocol::ThreadId;
use codex_utils_absolute_path::AbsolutePathBuf;
use codex_utils_path::paths_match_after_normalization;
use color_eyre::Result;
use color_eyre::eyre::bail;
use std::path::Path;

/// Read access to the Claude Code sessions stored on this machine.
#[derive(Clone)]
pub(crate) struct ClaudeSessions {
    host: ClaudeHost,
    fallback_cwd: AbsolutePathBuf,
}

impl ClaudeSessions {
    pub(crate) fn open(config: &Config) -> Self {
        // No session is started through this host, so it never reports events.
        let (host, _events) = ClaudeHost::new(&config.codex_home.join("azel"));
        Self {
            host,
            fallback_cwd: config.cwd.clone(),
        }
    }

    /// The stored session a user named by ID or, like Codex sessions, by title.
    ///
    /// # Errors
    ///
    /// Fails when a title is given and Claude Code's session store cannot be
    /// read, or several sessions carry that title.
    pub(crate) async fn find(&self, id_or_name: &str) -> Result<Option<SessionTarget>> {
        if let Ok(thread_id) = ThreadId::from_string(id_or_name) {
            let target = self
                .host
                .owns(&thread_id.to_string())
                .then_some(claude_target(thread_id));
            return Ok(target);
        }
        titled(self.list(/*cwd*/ None).await?, id_or_name)
    }

    /// Unarchived sessions; with `cwd`, only those recorded in that directory.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code's session store cannot be read.
    pub(crate) async fn list(&self, cwd: Option<&Path>) -> Result<Vec<Thread>> {
        let threads = self
            .host
            .list_threads_complete(
                /*archived*/ false,
                /*search*/ None,
                self.fallback_cwd.clone(),
            )
            .await?;
        Ok(recorded_in(threads, cwd))
    }

    /// The session `--last` reopens: the most recently updated one.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code's session store cannot be read.
    pub(crate) async fn latest(&self, cwd: Option<&Path>) -> Result<Option<SessionTarget>> {
        Ok(most_recent(self.list(cwd).await?))
    }

    /// A session with its full history.
    ///
    /// # Errors
    ///
    /// Fails when the session does not exist or cannot be read.
    pub(crate) async fn read(&self, thread_id: ThreadId) -> Result<Thread> {
        let opened = self
            .host
            .read_thread(&thread_id.to_string(), self.fallback_cwd.clone())
            .await?;
        let mut thread = opened.thread;
        thread.turns = opened.turns;
        Ok(thread)
    }
}

/// A Claude Code session as a startup target.
///
/// It carries no path: that field names a Codex rollout, and Claude Code
/// reopens a session from its own store by ID.
fn claude_target(thread_id: ThreadId) -> SessionTarget {
    SessionTarget {
        path: None,
        thread_id,
    }
}

fn recorded_in(mut threads: Vec<Thread>, cwd: Option<&Path>) -> Vec<Thread> {
    if let Some(cwd) = cwd {
        threads.retain(|thread| paths_match_after_normalization(thread.cwd.as_path(), cwd));
    }
    threads
}

fn titled(threads: Vec<Thread>, name: &str) -> Result<Option<SessionTarget>> {
    let mut matches = threads
        .into_iter()
        .filter(|thread| !name.trim().is_empty() && display_label(thread) == name);
    let Some(thread) = matches.next() else {
        return Ok(None);
    };
    if let Some(other) = matches.next() {
        bail!(
            "multiple Claude Code sessions match '{name}' ({} and {}); use the session UUID",
            thread.id,
            other.id
        );
    }
    Ok(ThreadId::from_string(&thread.id).ok().map(claude_target))
}

fn most_recent(threads: Vec<Thread>) -> Option<SessionTarget> {
    threads
        .into_iter()
        .max_by_key(|thread| thread.updated_at)
        .and_then(|thread| ThreadId::from_string(&thread.id).ok())
        .map(claude_target)
}

#[cfg(test)]
#[path = "claude_tests.rs"]
mod tests;
