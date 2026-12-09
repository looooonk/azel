//! Reads the account's quota with `agy usage --json`, the command Google
//! documents for checking quota from scripts.
//!
//! ACP reports no quota, so this is the only source. The CLI asks Google with
//! its own sign-in; Azel only reads what it prints. See
//! <https://antigravity.google/docs/cli/commands/usage/>.

use crate::binary::AntigravityBinary;
use crate::binary::run;
use crate::error::AntigravityError;
use serde::Deserialize;

/// The account's quota: groups of models that share limits, in the order
/// Antigravity lists them.
#[derive(Debug, Clone, PartialEq, Default, Deserialize)]
pub struct QuotaReport {
    #[serde(default)]
    pub groups: Vec<QuotaGroup>,
}

/// Models that share a set of limits, such as Antigravity's Gemini models.
#[derive(Debug, Clone, PartialEq, Default, Deserialize)]
pub struct QuotaGroup {
    /// The group's name, such as `Gemini Models`.
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub buckets: Vec<QuotaBucket>,
}

/// One limit of a group, such as its weekly limit.
#[derive(Debug, Clone, PartialEq, Default, Deserialize)]
pub struct QuotaBucket {
    #[serde(default)]
    pub id: String,
    /// The window the limit covers, such as `5h` or `weekly`.
    pub window: Option<String>,
    /// How much of the limit is left, from 0 to 1. Limits counted in units
    /// report `remaining_amount` instead and leave this out.
    pub remaining_fraction: Option<f64>,
    /// When the window resets, in RFC 3339. Left out, or the Unix epoch,
    /// while no window is running.
    pub reset_time: Option<String>,
    /// Whether the limit does not apply to this account.
    #[serde(default)]
    pub disabled: bool,
}

/// What `agy usage --json` prints: headless mode's result envelope, with the
/// quota under `command.data`.
#[derive(Deserialize)]
struct Envelope {
    status: Option<String>,
    response: Option<String>,
    command: Option<Command>,
}

#[derive(Deserialize)]
struct Command {
    data: Option<QuotaReport>,
}

impl QuotaReport {
    /// Reads the output of `agy usage --json`.
    ///
    /// # Errors
    ///
    /// Returns [`AntigravityError::Quota`] with Antigravity's own message when
    /// the output holds no quota, as when the account signs in with a Gemini
    /// API key, which `agy usage` does not support.
    pub fn parse(output: &str) -> Result<Self, AntigravityError> {
        let trimmed = output.trim();
        let Ok(envelope) = serde_json::from_str::<Envelope>(trimmed) else {
            return Err(AntigravityError::Quota(unexplained(trimmed)));
        };
        if let Some(report) = envelope.command.and_then(|command| command.data) {
            return Ok(report);
        }
        let reason = envelope
            .response
            .filter(|response| !response.trim().is_empty())
            .or(envelope.status)
            .unwrap_or_default();
        Err(AntigravityError::Quota(unexplained(reason.trim())))
    }
}

impl AntigravityBinary {
    /// Asks the CLI for the account's quota with `agy usage --json`.
    ///
    /// # Errors
    ///
    /// Fails when `agy` cannot run, does not answer in time, or reports no
    /// quota.
    pub async fn quota(&self) -> Result<QuotaReport, AntigravityError> {
        QuotaReport::parse(&run(self.path(), &["usage", "--json"]).await?)
    }
}

fn unexplained(reason: &str) -> String {
    if reason.is_empty() {
        "agy usage printed nothing".to_string()
    } else {
        reason.to_string()
    }
}

#[cfg(test)]
#[path = "quota_tests.rs"]
mod tests;
