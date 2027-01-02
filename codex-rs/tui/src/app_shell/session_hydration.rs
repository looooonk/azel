//! Loads session state in the background and keeps it current.
//!
//! This module decides which lookups to run and when. `lookup` runs them and
//! rejects stale answers, `apply` writes state into the shell, and `catalog`
//! handles the session list, which outlives any one session.

use super::DashboardRoute;
use super::ShellState;
use super::account_limits::AccountLimitsRefresh;
use super::backend::AccountBackend;
use super::backend::AppShellBackend;
use super::backend::SessionBackend;
use super::backend::ThreadRehydration;
use super::backend::TurnBackend;
use super::workspace;
use super::workspace::WorkspaceGitStatusProbe;
use catalog::CatalogLookup;
use codex_app_server_protocol::ThreadGoal;
use codex_app_server_protocol::ThreadUsage;
use codex_protocol::ThreadId;
use futures::FutureExt;
use futures::TryFutureExt;
use lookup::LookupResult;
use lookup::LookupScope;
use lookup::LookupSlot;
use lookup::RefreshableLookup;
use lookup::with_deadline;
use std::time::Duration;
use tokio::time::timeout;

mod apply;
mod catalog;
mod lookup;

pub(super) const SESSION_HYDRATION_LOOKUP_TIMEOUT: Duration = Duration::from_secs(/*secs*/ 5);
const THREAD_REVERT_RETRY_DELAY: Duration = Duration::from_secs(/*secs*/ 1);
const GOAL_LOOKUP: &str = "goal lookup";
const WORKSPACE_LOOKUP: &str = "workspace lookup";
const RATE_LIMIT_REFRESH: &str = "rate-limit refresh";
const THREAD_USAGE_REFRESH: &str = "thread usage refresh";

/// How a page of sessions joins the ones already listed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum SessionListLoad {
    Replace,
    Append,
}

#[derive(Default)]
pub(super) struct SessionHydrationState {
    pub(super) catalog: CatalogLookup,
    /// Counts invalidations, so a lookup from before one is stale even when the
    /// shell still shows the same thread.
    generation: u64,
    goal: LookupSlot<LookupResult<Option<ThreadGoal>>>,
    workspace: LookupSlot<WorkspaceGitStatusProbe>,
    rate_limits: RefreshableLookup<LookupResult<AccountLimitsRefresh>>,
    thread_usage: RefreshableLookup<LookupResult<Option<ThreadUsage>>>,
    thread_revert: LookupSlot<LookupResult<ThreadRehydration>>,
    thread_revert_enabled: bool,
    pub(super) thread_revert_cleanup_thread_ids: Vec<ThreadId>,
}

impl ShellState {
    fn lookup_scope(&self) -> LookupScope {
        LookupScope {
            generation: self.session_hydration.generation,
            thread_id: self.thread_id,
        }
    }

    pub(super) fn invalidate_session_hydration(&mut self) {
        // Account limits outlive the session, so an interrupted refresh is still owed.
        let rate_limits_refresh_due = self.session_hydration.rate_limits.is_pending();
        self.cancel_session_hydration();
        let hydration = &mut self.session_hydration;
        hydration.generation = hydration.generation.wrapping_add(1);
        hydration.thread_revert_enabled = false;
        hydration.thread_revert_cleanup_thread_ids.clear();
        hydration.rate_limits.refresh_due = rate_limits_refresh_due;
        hydration.thread_usage.loaded = false;
        hydration.thread_usage.refresh_due = true;
    }

    pub(super) fn start_replaced_session_hydration<S>(&mut self, app_server: &S)
    where
        S: AppShellBackend,
    {
        self.start_goal_hydration(app_server);
        self.start_workspace_hydration();
        self.start_rate_limits_hydration(app_server);
        self.start_thread_usage_hydration(app_server);
    }

    pub(super) fn begin_thread_revert_hydration<S>(
        &mut self,
        app_server: &S,
        cleanup_thread_ids: Vec<ThreadId>,
    ) where
        S: SessionBackend,
    {
        self.session_hydration.thread_revert_enabled = true;
        self.session_hydration.thread_revert_cleanup_thread_ids = cleanup_thread_ids;
        self.restart_thread_revert_hydration(app_server);
    }

    fn restart_thread_revert_hydration<S>(&mut self, app_server: &S)
    where
        S: SessionBackend,
    {
        self.spawn_thread_revert_hydration(app_server, Duration::ZERO);
    }

    fn retry_thread_revert_hydration<S>(&mut self, app_server: &S)
    where
        S: SessionBackend,
    {
        self.status = "retrying reverted session refresh".to_string();
        self.spawn_thread_revert_hydration(app_server, THREAD_REVERT_RETRY_DELAY);
    }

    fn spawn_thread_revert_hydration<S>(&mut self, app_server: &S, retry_delay: Duration)
    where
        S: SessionBackend,
    {
        let scope = self.lookup_scope();
        let lookup = app_server.thread_rehydrate_in_background(self.thread_id);
        self.session_hydration
            .thread_revert
            .start(scope, async move {
                if !retry_delay.is_zero() {
                    tokio::time::sleep(retry_delay).await;
                }
                lookup.await.map_err(|err| err.to_string())
            });
    }

    async fn poll_thread_revert<S>(&mut self, app_server: &S) -> bool
    where
        S: SessionBackend,
    {
        let Some(finished) = self.session_hydration.thread_revert.take_finished().await else {
            return false;
        };
        let lookup = match finished {
            Ok(lookup) => lookup,
            Err(err) if err.is_cancelled() => return false,
            Err(err) => {
                tracing::warn!(%err, "reverted session lookup task failed");
                self.retry_thread_revert_hydration(app_server);
                return true;
            }
        };
        if lookup.scope != self.lookup_scope() {
            return false;
        }
        // The revert cleared the transcript, so a stale or failed answer is asked
        // for again instead of dropped.
        if lookup.revision != self.session_hydration.thread_revert.revision() {
            self.restart_thread_revert_hydration(app_server);
            return true;
        }
        match lookup.value {
            Ok(rehydration) => self.apply_reverted_thread(app_server, rehydration),
            Err(err) => {
                tracing::warn!(%err, "failed to hydrate reverted session");
                self.retry_thread_revert_hydration(app_server);
            }
        }
        true
    }

    pub(super) fn mark_thread_revert_hydration_stale(&mut self) {
        if self.session_hydration.thread_revert.is_running() {
            self.session_hydration.thread_revert.supersede();
        }
    }

    pub(super) fn reverted_thread_refresh_enabled(&self) -> bool {
        self.session_hydration.thread_revert_enabled
    }

    pub(super) fn is_thread_revert_hydrating(&self) -> bool {
        self.session_hydration.thread_revert.is_running()
    }

    pub(super) fn start_initial_dashboard_hydration<S>(&mut self, app_server: &S)
    where
        S: AppShellBackend,
    {
        self.start_workspace_hydration();
        self.start_session_list_refresh(app_server);
        self.start_rate_limits_hydration(app_server);
        self.start_thread_usage_hydration(app_server);
    }

    fn start_rate_limits_hydration<S>(&mut self, app_server: &S)
    where
        S: AccountBackend,
    {
        if !self.session_hydration.rate_limits.claim() {
            return;
        }
        let scope = self.lookup_scope();
        let lookup = app_server.account_limits_refresh_in_background();
        self.session_hydration
            .rate_limits
            .lookup
            .start(scope, with_deadline(RATE_LIMIT_REFRESH, lookup.map(Ok)));
    }

    fn start_thread_usage_hydration<S>(&mut self, app_server: &S)
    where
        S: SessionBackend,
    {
        if !self.session_hydration.thread_usage.claim() {
            return;
        }
        let scope = self.lookup_scope();
        let lookup = app_server.thread_usage_in_background(self.thread_id);
        self.session_hydration
            .thread_usage
            .lookup
            .start(scope, with_deadline(THREAD_USAGE_REFRESH, lookup));
    }

    pub(super) fn start_initial_goal_hydration<S>(&mut self, app_server: &S)
    where
        S: TurnBackend,
    {
        self.start_goal_hydration(app_server);
    }

    fn start_goal_hydration<S>(&mut self, app_server: &S)
    where
        S: TurnBackend,
    {
        if self.session_hydration.goal.is_running() {
            return;
        }
        let scope = self.lookup_scope();
        let lookup = app_server.thread_goal_get_in_background(self.thread_id);
        self.session_hydration.goal.start(
            scope,
            with_deadline(GOAL_LOOKUP, lookup.map_ok(|response| response.goal)),
        );
    }

    fn start_workspace_hydration(&mut self) {
        if self.session_hydration.workspace.is_running() {
            return;
        }
        let Some(runner) = self.workspace_command_runner.clone() else {
            self.record_workspace_git_probe(WorkspaceGitStatusProbe::Unavailable);
            return;
        };
        let scope = self.lookup_scope();
        let thread_id = self.thread_id;
        let cwd = std::path::PathBuf::from(&self.cwd);
        self.session_hydration.workspace.start(scope, async move {
            let probe = workspace::load_git_status(runner.as_ref(), &cwd);
            match timeout(SESSION_HYDRATION_LOOKUP_TIMEOUT, probe).await {
                Ok(probe) => probe,
                Err(_) => {
                    tracing::warn!(%thread_id, "{WORKSPACE_LOOKUP} timed out");
                    WorkspaceGitStatusProbe::Unavailable
                }
            }
        });
    }

    pub(super) fn has_pending_session_hydration(&self) -> bool {
        let hydration = &self.session_hydration;
        self.projects.preview_task.is_some()
            || self.projects.task.is_some()
            || hydration.goal.is_running()
            || hydration.workspace.is_running()
            || hydration.catalog.is_running()
            || hydration.rate_limits.is_pending()
            || hydration.thread_usage.is_pending()
            || hydration.thread_revert.is_running()
            || self.has_pending_goal_rate_limit_recovery()
    }

    /// Applies every lookup that has finished, then starts any refresh that is
    /// due. Returns whether the shell needs to be drawn again.
    pub(super) async fn poll_session_hydration<S>(&mut self, app_server: &S) -> bool
    where
        S: AppShellBackend,
    {
        let mut changed = self.poll_projects().await;
        changed |= self.poll_thread_revert(app_server).await;

        let scope = self.lookup_scope();
        if let Some(result) = self
            .session_hydration
            .goal
            .take_current(scope, GOAL_LOOKUP)
            .await
        {
            match result {
                Ok(goal) => {
                    self.record_active_goal(goal);
                    changed = true;
                }
                Err(err) => tracing::warn!(%err, "failed to hydrate session goal"),
            }
        }
        if let Some(probe) = self
            .session_hydration
            .workspace
            .take_current(scope, WORKSPACE_LOOKUP)
            .await
        {
            self.record_workspace_git_probe(probe);
            changed = true;
        }
        changed |= self.poll_session_list().await;
        if let Some(result) = self
            .session_hydration
            .rate_limits
            .lookup
            .take_current(scope, RATE_LIMIT_REFRESH)
            .await
        {
            match result {
                Ok(refresh) => changed |= self.record_account_limits(refresh),
                Err(err) => tracing::warn!(%err, "failed to refresh rate limits"),
            }
        }
        if let Some(result) = self
            .session_hydration
            .thread_usage
            .lookup
            .take_current(scope, THREAD_USAGE_REFRESH)
            .await
        {
            match result {
                Ok(usage) => {
                    self.record_thread_usage(usage);
                    changed = true;
                }
                Err(err) => tracing::debug!(%err, "failed to refresh thread usage"),
            }
        }

        if self.workspace_status_refresh_due && self.active_turn_id.is_none() {
            self.start_workspace_status_refresh();
        }
        // A failed lookup is not retried here; only an explicit request is.
        if self.session_hydration.rate_limits.refresh_due {
            self.start_rate_limits_hydration(app_server);
        }
        if self.session_hydration.thread_usage.refresh_due {
            self.start_thread_usage_hydration(app_server);
        }
        changed |= self.poll_goal_rate_limit_recovery().await;
        self.maybe_start_goal_rate_limit_recovery(app_server);
        changed
    }

    pub(super) fn start_workspace_status_refresh(&mut self) {
        self.start_workspace_hydration();
    }

    pub(super) fn poll_workspace_status_if_visible(&mut self) {
        if self.dashboard_visible && self.dashboard_route == DashboardRoute::Status {
            self.start_workspace_hydration();
        }
    }

    pub(super) fn cancel_session_hydration(&mut self) {
        if let Some(task) = self.projects.task.take() {
            task.abort();
        }
        self.projects.requested_page = None;
        let hydration = &mut self.session_hydration;
        hydration.goal.cancel();
        hydration.workspace.cancel();
        hydration.catalog.cancel();
        hydration.rate_limits.lookup.cancel();
        hydration.thread_usage.lookup.cancel();
        hydration.thread_revert.cancel();
        self.cancel_goal_rate_limit_recovery();
    }
}

#[cfg(test)]
#[path = "session_hydration_tests.rs"]
mod tests;
