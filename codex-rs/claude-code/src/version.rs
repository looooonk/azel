//! Claude Code releases Azel has been tested against.
//!
//! Raise [`TESTED`] only after the live compatibility tests and the recorded
//! protocol fixtures pass against the new release. Raise [`MINIMUM`] when Azel
//! starts depending on behavior that older releases lack.

use semver::Version;
use std::fmt;

/// The oldest Claude Code release whose headless interface Azel relies on.
const MINIMUM: Version = Version::new(2, 1, 332);

/// The newest Claude Code release covered by Azel's fixtures and live tests.
const TESTED: Version = Version::new(2, 1, 332);

/// The range of Claude Code releases this build of Azel supports.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SupportedVersions {
    /// Releases older than this are refused.
    pub minimum: ClaudeCodeVersion,
    /// Releases newer than this run with a warning.
    pub tested: ClaudeCodeVersion,
}

/// Returns the Claude Code releases this build of Azel supports.
pub fn supported_versions() -> SupportedVersions {
    SupportedVersions {
        minimum: ClaudeCodeVersion(MINIMUM),
        tested: ClaudeCodeVersion(TESTED),
    }
}

/// A Claude Code release number, as printed by `claude --version`.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct ClaudeCodeVersion(Version);

impl ClaudeCodeVersion {
    /// Parses the output of `claude --version`, such as `2.1.332 (Claude Code)`.
    ///
    /// # Errors
    ///
    /// Returns the trimmed first line when it does not start with a semantic
    /// version.
    pub fn parse_version_output(output: &str) -> Result<Self, String> {
        let first_line = output.lines().next().unwrap_or_default().trim();
        let candidate = first_line.split_whitespace().next().unwrap_or_default();
        Version::parse(candidate)
            .map(Self)
            .map_err(|_| first_line.to_string())
    }

    /// Classifies this release against [`supported_versions`].
    pub fn compatibility(&self) -> Compatibility {
        let supported = supported_versions();
        if *self < supported.minimum {
            Compatibility::TooOld {
                minimum: supported.minimum,
            }
        } else if *self > supported.tested {
            Compatibility::Untested {
                tested: supported.tested,
            }
        } else {
            Compatibility::Supported
        }
    }
}

impl fmt::Display for ClaudeCodeVersion {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.fmt(f)
    }
}

/// How an installed Claude Code release relates to the supported range.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Compatibility {
    /// Within the tested range.
    Supported,
    /// Newer than any release Azel has been tested against. Sessions may start,
    /// but the user should be told the integration is unverified.
    Untested { tested: ClaudeCodeVersion },
    /// Older than the minimum. Sessions must not start.
    TooOld { minimum: ClaudeCodeVersion },
}

#[cfg(test)]
#[path = "version_tests.rs"]
mod tests;
