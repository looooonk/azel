//! Writes session state into the shell, whether a lookup, a live notification,
//! or a command produced it.
//!
//! Recording state makes any lookup already running for it stale, so a slow
//! answer never overwrites something newer.

use crate::app_shell::ShellState;
use crate::app_shell::account_limits::AccountLimitsRefresh;
use crate::app_shell::workspace::WorkspaceGitStatusProbe;
use codex_app_server_protocol::ThreadGoal;
use codex_app_server_protocol::ThreadUsage;

impl ShellState {
    pub(in crate::app_shell) fn inherit_rate_limits(&mut self, source: &ShellState) {
        self.rate_limits.clone_from(&source.rate_limits);
        self.session_hydration.rate_limits.loaded = source.session_hydration.rate_limits.loaded;
    }

    pub(in crate::app_shell) fn record_active_goal(&mut self, goal: Option<ThreadGoal>) {
        self.session_hydration.goal.supersede();
        self.active_goal = goal;
        self.goal_status_changed_for_rate_limit_recovery();
    }

    pub(in crate::app_shell) fn record_workspace_git_probe(
        &mut self,
        probe: WorkspaceGitStatusProbe,
    ) {
        self.session_hydration.workspace.supersede();
        match probe {
            WorkspaceGitStatusProbe::Found(status) => {
                if let Some(git_root) = status.git_root.as_deref() {
                    self.diff_store.set_git_root(git_root);
                    self.refresh_open_diff_view();
                }
                self.workspace_git_status = Some(status);
            }
            WorkspaceGitStatusProbe::NotRepository => {
                self.diff_store.confirm_no_git_root();
                self.refresh_open_diff_view();
                self.workspace_git_status = None;
            }
            WorkspaceGitStatusProbe::Unavailable => {
                self.workspace_git_status = None;
            }
        }
        self.workspace_status_refresh_due = false;
    }

    pub(in crate::app_shell) fn reset_workspace_git_status(&mut self) {
        self.session_hydration.workspace.supersede();
        self.workspace_git_status = None;
        self.workspace_status_refresh_due = false;
    }

    pub(in crate::app_shell) fn mark_workspace_status_refresh_due(&mut self) {
        self.session_hydration.workspace.supersede();
        self.workspace_status_refresh_due = true;
    }

    /// Applies a refresh of the account limits. Returns `false` without changing
    /// anything if no harness answered.
    pub(in crate::app_shell) fn record_account_limits(
        &mut self,
        refresh: AccountLimitsRefresh,
    ) -> bool {
        // Naming every field makes a new harness a compile error here, so its
        // answer cannot be mistaken for silence.
        if let AccountLimitsRefresh {
            codex: None,
            claude: None,
            antigravity: None,
        } = refresh
        {
            tracing::warn!("no harness reported account limits");
            return false;
        }
        // Only Codex's own answer says whether a Codex goal may continue.
        if let Some(codex) = &refresh.codex {
            self.rate_limits_refreshed_for_goal_recovery(codex);
        }
        self.session_hydration.rate_limits.record_loaded();
        refresh.merge_into(&mut self.rate_limits);
        true
    }

    pub(in crate::app_shell) fn request_rate_limits_refresh(&mut self) {
        self.session_hydration.rate_limits.request_refresh();
    }

    pub(in crate::app_shell) fn record_thread_usage(&mut self, mut usage: Option<ThreadUsage>) {
        self.session_hydration.thread_usage.record_loaded();
        if let (Some(previous), Some(current)) = (&self.thread_usage, &mut usage) {
            keep_estimates_through_transient_zeros(previous, current);
        }
        self.thread_usage = usage;
    }

    pub(in crate::app_shell) fn request_thread_usage_refresh(&mut self) {
        self.session_hydration.thread_usage.request_refresh();
    }
}

/// Treats a zero after a positive estimate as one the server has not recomputed
/// yet, and keeps the earlier value. Each estimate is judged on its own.
fn keep_estimates_through_transient_zeros(previous: &ThreadUsage, current: &mut ThreadUsage) {
    let transient_zero_credits =
        current.estimated_usage_credits_micros == 0 && previous.estimated_usage_credits_micros > 0;
    if transient_zero_credits {
        current.estimated_usage_credits_micros = previous.estimated_usage_credits_micros;
    }
    let transient_zero_cost = current.estimated_usage_usd_micros == Some(0)
        && previous
            .estimated_usage_usd_micros
            .is_some_and(|value| value > 0);
    if transient_zero_cost {
        current.estimated_usage_usd_micros = previous.estimated_usage_usd_micros;
    }
    if (transient_zero_credits || transient_zero_cost) && current.groups.is_empty() {
        current.groups.clone_from(&previous.groups);
    }
}

#[cfg(test)]
#[path = "apply_tests.rs"]
mod tests;
