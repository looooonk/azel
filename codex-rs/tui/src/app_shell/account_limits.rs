//! Account limits, refreshed one harness at a time.
//!
//! Codex, Claude Code, and Antigravity meter separate subscriptions. A refresh
//! keeps their answers apart, so a harness that fails or stalls costs only its
//! own update, and one subscription's quota is never read as another's.

use crate::app_server_session::app_server_rate_limit_snapshots;
use azel_antigravity_bridge::ANTIGRAVITY_LIMIT_ID;
use azel_claude_bridge::CLAUDE_LIMIT_ID;
use codex_app_server_protocol::GetAccountRateLimitsResponse;
use codex_app_server_protocol::RateLimitSnapshot;
use color_eyre::Result;
use std::future::Future;
use std::time::Duration;

/// How long one harness may take to answer. It is shorter than the shell's
/// lookup deadline, so a stalled harness cannot discard the other's answer.
pub(super) const HARNESS_ANSWER_BUDGET: Duration = Duration::from_secs(/*secs*/ 4);

/// What one refresh learned. A harness that gave no answer is `None`.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct AccountLimitsRefresh {
    /// Codex's limits, as the app-server reported them.
    pub(super) codex: Option<GetAccountRateLimitsResponse>,
    /// The Claude subscription's limits.
    pub(super) claude: Option<RateLimitSnapshot>,
    /// The limits of Antigravity's Gemini models.
    pub(super) antigravity: Option<RateLimitSnapshot>,
}

impl AccountLimitsRefresh {
    /// Asks every harness at once and gives each `budget` to answer.
    ///
    /// Never fails and never waits longer than `budget`: a harness that
    /// errors or runs out of time is left out of the result.
    pub(super) async fn gather(
        codex: impl Future<Output = Result<GetAccountRateLimitsResponse>>,
        claude: impl Future<Output = Option<RateLimitSnapshot>>,
        antigravity: impl Future<Output = Option<RateLimitSnapshot>>,
        budget: Duration,
    ) -> Self {
        let (codex, claude, antigravity) = tokio::join!(
            tokio::time::timeout(budget, codex),
            tokio::time::timeout(budget, claude),
            tokio::time::timeout(budget, antigravity),
        );
        let codex = match codex {
            Ok(Ok(response)) => Some(response),
            Ok(Err(error)) => {
                tracing::warn!("could not read Codex account limits: {error:#}");
                None
            }
            Err(_) => {
                tracing::warn!("Codex account limits did not arrive within {budget:?}");
                None
            }
        };
        Self {
            codex,
            claude: claude.ok().flatten(),
            antigravity: antigravity.ok().flatten(),
        }
    }

    /// Folds this refresh into the limits already on screen.
    ///
    /// A harness that answered replaces everything known about it, so limits
    /// it stopped reporting disappear. A harness that did not answer keeps its
    /// last known limits. Codex's limits come first, where an update without a
    /// limit ID expects to find them, then Claude Code's, then Antigravity's.
    pub(super) fn merge_into(self, limits: &mut Vec<RateLimitSnapshot>) {
        let last_known = |id: &str, limits: &[RateLimitSnapshot]| {
            limits
                .iter()
                .find(|limit| limit.limit_id.as_deref() == Some(id))
                .cloned()
        };
        let claude = self.claude.or_else(|| last_known(CLAUDE_LIMIT_ID, limits));
        let antigravity = self
            .antigravity
            .or_else(|| last_known(ANTIGRAVITY_LIMIT_ID, limits));
        if let Some(codex) = self.codex {
            *limits = app_server_rate_limit_snapshots(codex);
        }
        limits.retain(|limit| {
            !matches!(
                limit.limit_id.as_deref(),
                Some(CLAUDE_LIMIT_ID | ANTIGRAVITY_LIMIT_ID)
            )
        });
        limits.extend(claude);
        limits.extend(antigravity);
    }
}

#[cfg(test)]
#[path = "account_limits_tests.rs"]
mod tests;
