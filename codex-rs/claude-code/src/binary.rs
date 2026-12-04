//! Locates the Claude Code binary and checks it before any session starts.

use crate::error::ClaudeCodeError;
use crate::version::ClaudeCodeVersion;
use crate::version::Compatibility;
use std::path::Path;
use std::path::PathBuf;
use std::process::Stdio;
use std::time::Duration;

/// Probe commands only print text; anything slower than this is treated as hung.
const PROBE_TIMEOUT: Duration = Duration::from_secs(15);

/// Command-line flags Azel's headless sessions depend on.
///
/// They are checked against `claude --help` so that a release that drops one
/// fails before a session starts instead of partway through it.
pub const REQUIRED_FLAGS: &[&str] = &[
    "--print",
    "--input-format",
    "--output-format",
    "--verbose",
    "--include-partial-messages",
    "--permission-prompt-tool",
    "--permission-mode",
    "--model",
    "--effort",
    "--resume",
    "--fork-session",
    "--session-id",
    "--setting-sources",
    "--allow-dangerously-skip-permissions",
    "--add-dir",
    "--no-session-persistence",
];

/// An installed Claude Code executable and the release it reports.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClaudeCodeBinary {
    path: PathBuf,
    version: ClaudeCodeVersion,
}

impl ClaudeCodeBinary {
    /// Finds `claude` on `PATH`, then in the locations its installers use, so
    /// Azel still finds it when launched without a login shell's `PATH`.
    ///
    /// # Errors
    ///
    /// Returns [`ClaudeCodeError::NotInstalled`] when no executable is found,
    /// or any error from [`ClaudeCodeBinary::at_path`].
    pub async fn locate() -> Result<Self, ClaudeCodeError> {
        let path = which::which("claude")
            .ok()
            .or_else(installer_location)
            .ok_or(ClaudeCodeError::NotInstalled)?;
        Self::at_path(path).await
    }

    /// Reads the release of the executable at `path`.
    ///
    /// # Errors
    ///
    /// Fails when the executable cannot run, does not answer in time, or does
    /// not print a version.
    pub async fn at_path(path: impl Into<PathBuf>) -> Result<Self, ClaudeCodeError> {
        let path = path.into();
        let output = probe(&path, "--version").await?;
        let version = ClaudeCodeVersion::parse_version_output(&output).map_err(|output| {
            ClaudeCodeError::UnrecognizedVersion {
                path: path.clone(),
                output,
            }
        })?;
        Ok(Self { path, version })
    }

    /// The executable's path.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// The release the executable reported.
    pub fn version(&self) -> &ClaudeCodeVersion {
        &self.version
    }

    /// Classifies the release against the versions Azel supports.
    pub fn compatibility(&self) -> Compatibility {
        self.version.compatibility()
    }

    /// Returns the [`REQUIRED_FLAGS`] that `claude --help` does not list.
    ///
    /// # Errors
    ///
    /// Fails when the help command cannot run or does not answer in time.
    pub async fn missing_flags(&self) -> Result<Vec<&'static str>, ClaudeCodeError> {
        let help = probe(&self.path, "--help").await?;
        Ok(missing_flags_in(&help))
    }
}

fn missing_flags_in(help: &str) -> Vec<&'static str> {
    let listed: Vec<&str> = help
        .split(|character: char| !(character.is_ascii_alphanumeric() || character == '-'))
        .filter(|token| token.starts_with("--"))
        .collect();
    REQUIRED_FLAGS
        .iter()
        .copied()
        .filter(|flag| !listed.contains(flag))
        .collect()
}

fn installer_location() -> Option<PathBuf> {
    let home = dirs::home_dir()?;
    [".local/bin/claude", ".claude/local/claude"]
        .into_iter()
        .map(|relative| home.join(relative))
        .find(|candidate| candidate.is_file())
}

/// Runs `path argument` and returns its standard output, or its standard error
/// when nothing was printed to standard output.
async fn probe(path: &Path, argument: &'static str) -> Result<String, ClaudeCodeError> {
    let mut command = tokio::process::Command::new(path);
    command
        .arg(argument)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let output = tokio::time::timeout(PROBE_TIMEOUT, command.output())
        .await
        .map_err(|_| ClaudeCodeError::ProbeTimedOut {
            path: path.to_path_buf(),
            argument,
            seconds: PROBE_TIMEOUT.as_secs(),
        })?
        .map_err(|source| ClaudeCodeError::Spawn {
            path: path.to_path_buf(),
            source,
        })?;
    let stream = if output.stdout.is_empty() {
        output.stderr
    } else {
        output.stdout
    };
    Ok(String::from_utf8_lossy(&stream).into_owned())
}

#[cfg(test)]
#[path = "binary_tests.rs"]
mod tests;
