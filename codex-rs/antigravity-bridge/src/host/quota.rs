//! The account's quota, as `agy usage` reports it, kept for the dashboards.
//!
//! ACP reports no quota, and `agy usage` takes seconds and asks Google each
//! time it runs. So the host answers from the last read at once and reads
//! again in the background: when that read is older than [`MAX_AGE`], and
//! after each prompt, since prompts spend quota. Each read is announced as one
//! rate-limit update per group of models.

use super::AntigravityHost;
use super::BridgeError;
use super::Launcher;
use super::lock;
use crate::usage::rate_limit_snapshots;
use azel_antigravity::QuotaReport;
use codex_app_server_protocol::AccountRateLimitsUpdatedNotification;
use codex_app_server_protocol::RateLimitSnapshot;
use codex_app_server_protocol::ServerNotification;
use std::time::Duration;
use std::time::Instant;

/// How long a read stays current when no prompt has run since.
const MAX_AGE: Duration = Duration::from_secs(5 * 60);

#[derive(Default)]
pub(super) struct Quota {
    limits: Option<Vec<RateLimitSnapshot>>,
    /// When the latest read began, whether or not it succeeded, so a missing
    /// or signed-out `agy` is not asked again on every call.
    began: Option<Instant>,
    reading: bool,
    /// Whether a prompt ended during the read under way, which may have
    /// missed what it spent.
    read_again: bool,
}

impl AntigravityHost {
    /// The account's limits as last read: one snapshot per group of models,
    /// the main group first. Missing or old limits are read again in the
    /// background and announced, so the caller never waits for `agy`.
    pub fn rate_limits(&self) -> Option<Vec<RateLimitSnapshot>> {
        let (limits, old) = {
            let quota = lock(&self.inner.quota);
            let old = quota.began.is_none_or(|began| began.elapsed() >= MAX_AGE);
            (quota.limits.clone(), old)
        };
        if old {
            self.refresh_rate_limits();
        }
        limits
    }

    /// Reads the limits in the background and announces them. A request
    /// during a read starts another once it ends.
    pub(super) fn refresh_rate_limits(&self) {
        {
            let mut quota = lock(&self.inner.quota);
            if quota.reading {
                quota.read_again = true;
                return;
            }
            quota.reading = true;
            quota.began = Some(Instant::now());
        }
        let host = self.clone();
        tokio::spawn(async move { host.read_rate_limits().await });
    }

    async fn read_rate_limits(&self) {
        let limits = match self.read_quota().await {
            Ok(report) => Some(rate_limit_snapshots(&report)),
            Err(error) => {
                tracing::debug!("could not read Antigravity's quota: {error}");
                None
            }
        };
        let again = {
            let mut quota = lock(&self.inner.quota);
            quota.reading = false;
            if let Some(limits) = &limits {
                quota.limits = Some(limits.clone());
            }
            std::mem::take(&mut quota.read_again)
        };
        self.emit(limits.into_iter().flatten().map(|rate_limits| {
            ServerNotification::AccountRateLimitsUpdated(AccountRateLimitsUpdatedNotification {
                rate_limits,
            })
        }));
        if again {
            self.refresh_rate_limits();
        }
    }

    async fn read_quota(&self) -> Result<QuotaReport, BridgeError> {
        match &self.inner.launcher {
            Launcher::Installed(_) => Ok(self.binary().await?.quota().await?),
            #[cfg(test)]
            Launcher::Test { quota, .. } => Ok(quota()?),
        }
    }
}

#[cfg(test)]
#[path = "quota_tests.rs"]
mod tests;
