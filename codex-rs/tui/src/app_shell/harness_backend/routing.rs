//! Decides which harness a backend call goes to.
//!
//! A call names its harness through a thread, a server request, or the kind of
//! workspace request it makes. The backend asks here once per call and then
//! only forwards it, so every call agrees on who owns a thread.

use super::AntigravitySide;
use super::ClaudeSide;
use super::HarnessBackend;
use super::antigravity_workspace::routes_to_antigravity;
use super::workspace::routes_to_claude;
use crate::app_server_session::AppServerSession;
use crate::app_shell::workspace_requests::WorkspaceRequest;
use crate::harness::Harness;
use azel_antigravity_bridge::is_antigravity_request;
use azel_claude_bridge::is_claude_request;
use codex_app_server_protocol::RequestId;
use codex_protocol::ThreadId;
use color_eyre::Result;
use futures::future::BoxFuture;
use std::future::Future;

/// Tells which harness owns a thread. Codex owns every thread that no bridged
/// harness claims.
#[derive(Clone, Copy)]
pub(super) struct ThreadOwners<'a> {
    claude: &'a ClaudeSide,
    antigravity: &'a AntigravitySide,
}

/// Threads by the harness that owns them, each list in the order given.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct ThreadsByHarness {
    pub(super) codex: Vec<ThreadId>,
    pub(super) claude: Vec<ThreadId>,
    pub(super) antigravity: Vec<ThreadId>,
}

impl ThreadOwners<'_> {
    /// The harness that owns a thread. Claude Code is asked first, so it keeps
    /// a thread that both bridged harnesses claim.
    pub(super) fn of(self, thread_id: ThreadId) -> Harness {
        if self.claude.owns(thread_id) {
            Harness::ClaudeCode
        } else if self.antigravity.owns(thread_id) {
            Harness::Antigravity
        } else {
            Harness::Codex
        }
    }

    /// The harness that owns a thread named in a request. Codex gets an ID
    /// that is not a thread ID, and reports the error itself.
    pub(super) fn of_id(self, thread_id: &str) -> Harness {
        ThreadId::from_string(thread_id).map_or(Harness::Codex, |id| self.of(id))
    }

    pub(super) fn group(self, thread_ids: Vec<ThreadId>) -> ThreadsByHarness {
        let mut threads = ThreadsByHarness::default();
        for id in thread_ids {
            match self.of(id) {
                Harness::Codex => threads.codex.push(id),
                Harness::ClaudeCode => threads.claude.push(id),
                Harness::Antigravity => threads.antigravity.push(id),
            }
        }
        threads
    }
}

/// The harness that asked a server request and waits for its answer.
pub(super) fn request_harness(request_id: &RequestId) -> Harness {
    if is_claude_request(request_id) {
        Harness::ClaudeCode
    } else if is_antigravity_request(request_id) {
        Harness::Antigravity
    } else {
        Harness::Codex
    }
}

/// The harness that answers a workspace request made from a thread that
/// `owner` runs. Some requests name their harness whoever owns the thread.
pub(super) fn workspace_harness(request: &WorkspaceRequest, owner: Harness) -> Harness {
    // Antigravity is asked first: it explains that it has no Claude Code
    // reports, which Claude Code would otherwise try to answer.
    if routes_to_antigravity(request, owner == Harness::Antigravity) {
        Harness::Antigravity
    } else if routes_to_claude(request, owner == Harness::ClaudeCode) {
        Harness::ClaudeCode
    } else {
        Harness::Codex
    }
}

impl HarnessBackend {
    /// Marks a stored session chosen at startup as a Claude Code session.
    ///
    /// The router knows the Claude Code sessions it has listed or started. One
    /// picked before the shell exists is neither, and its ID alone does not say
    /// which harness owns it.
    pub(in crate::app_shell) fn remember_claude_session(&self, thread_id: ThreadId) {
        self.claude.remember(&thread_id.to_string());
    }

    pub(super) fn owners(&self) -> ThreadOwners<'_> {
        ThreadOwners {
            claude: &self.claude,
            antigravity: &self.antigravity,
        }
    }

    pub(super) fn harness_of(&self, thread_id: ThreadId) -> Harness {
        self.owners().of(thread_id)
    }

    /// For requests whose only argument is a thread ID.
    pub(super) fn route_thread<'a, T, Claude, Antigravity, Codex>(
        &'a self,
        thread_id: ThreadId,
        claude: impl FnOnce(&'a ClaudeSide, ThreadId) -> Claude,
        antigravity: impl FnOnce(&'a AntigravitySide, ThreadId) -> Antigravity,
        codex: impl FnOnce(&'a AppServerSession, ThreadId) -> Codex,
    ) -> BoxFuture<'static, Result<T>>
    where
        T: 'static,
        Claude: Future<Output = Result<T>> + Send + 'static,
        Antigravity: Future<Output = Result<T>> + Send + 'static,
        Codex: Future<Output = Result<T>> + Send + 'static,
    {
        self.route(thread_id, thread_id, claude, antigravity, codex)
    }

    /// Move the request into its owner's handler. A request can contain the
    /// entire config or large attachments, so avoid cloning it for each route.
    ///
    /// Box only the selected future. Keeping all three variants inline made a
    /// resume future about 2 MiB in debug builds, enough to overflow the main
    /// thread's stack as the action queue wrapped it.
    pub(super) fn route<'a, P, T, Claude, Antigravity, Codex>(
        &'a self,
        thread_id: ThreadId,
        params: P,
        claude: impl FnOnce(&'a ClaudeSide, P) -> Claude,
        antigravity: impl FnOnce(&'a AntigravitySide, P) -> Antigravity,
        codex: impl FnOnce(&'a AppServerSession, P) -> Codex,
    ) -> BoxFuture<'static, Result<T>>
    where
        T: 'static,
        Claude: Future<Output = Result<T>> + Send + 'static,
        Antigravity: Future<Output = Result<T>> + Send + 'static,
        Codex: Future<Output = Result<T>> + Send + 'static,
    {
        match self.harness_of(thread_id) {
            Harness::ClaudeCode => Box::pin(claude(&self.claude, params)),
            Harness::Antigravity => Box::pin(antigravity(&self.antigravity, params)),
            Harness::Codex => Box::pin(codex(&self.codex, params)),
        }
    }
}

#[cfg(test)]
#[path = "routing_tests.rs"]
mod tests;
