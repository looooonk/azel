//! Locates the Antigravity CLI and checks that it offers an ACP server.

use crate::error::AntigravityError;
use std::cmp::Ordering;
use std::path::Path;
use std::path::PathBuf;
use std::process::Stdio;
use std::time::Duration;

/// The `agy` release Azel's live tests and fixtures were recorded with.
pub const TESTED_VERSION: &str = "1.5.26";

/// The commands Azel runs besides `agy acp` only print text; anything slower
/// than this is treated as hung.
const COMMAND_TIMEOUT: Duration = Duration::from_secs(15);

/// What `agy acp --help` says when the installed release includes ACP.
const ACP_HELP_MARKER: &str = "Agent Client Protocol";

/// The directory the Antigravity CLI keeps this user's data in. Azel never
/// reads it; the path only names Antigravity conversations in Azel's
/// project catalog.
pub fn data_home() -> Option<PathBuf> {
    dirs::home_dir().map(|home| home.join(".gemini").join("antigravity-cli"))
}

/// An installed `agy` executable that offers ACP.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AntigravityBinary {
    path: PathBuf,
    version: String,
    pub(crate) session_workers: bool,
    pub(crate) skip_permissions: bool,
}

impl AntigravityBinary {
    /// Finds `agy` on `PATH`, then where Google's installer puts it, so Azel
    /// still finds it when Finder launches it without a login shell's `PATH`.
    ///
    /// # Errors
    ///
    /// Returns [`AntigravityError::NotInstalled`] when no executable is
    /// found, or any error from [`AntigravityBinary::at_path`].
    pub async fn locate() -> Result<Self, AntigravityError> {
        let path = which::which("agy")
            .ok()
            .or_else(|| installer_location(dirs::home_dir().as_deref()))
            .ok_or(AntigravityError::NotInstalled)?;
        Self::at_path(path).await
    }

    /// Checks the executable at `path`: its release, and that it has ACP.
    ///
    /// # Errors
    ///
    /// Fails when the executable cannot run, does not answer in time, does
    /// not print a version, or has no `acp` command.
    pub async fn at_path(path: impl Into<PathBuf>) -> Result<Self, AntigravityError> {
        let path = path.into();
        let output = run(&path, &["--version"]).await?;
        let version =
            parse_version(&output).ok_or_else(|| AntigravityError::UnrecognizedVersion {
                path: path.clone(),
                output: output.trim().to_string(),
            })?;
        let help = run(&path, &["acp", "--help"]).await?;
        if !help.contains(ACP_HELP_MARKER) {
            return Err(AntigravityError::NoAcp { path, version });
        }
        Ok(Self {
            path,
            version,
            session_workers: help.contains("--process-per-session"),
            skip_permissions: help.contains("--dangerously-skip-permissions"),
        })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// The release `agy --version` reported, such as `1.5.26`.
    pub fn version(&self) -> &str {
        &self.version
    }

    /// Whether this release is newer than the one Azel was tested with. Azel
    /// still runs it, since `agy` updates itself, but says so in the log.
    pub fn is_newer_than_tested(&self) -> bool {
        compare_versions(&self.version, TESTED_VERSION) == Ordering::Greater
    }
}

/// The first dotted number in `agy --version` output.
fn parse_version(output: &str) -> Option<String> {
    output
        .split_whitespace()
        .map(|word| word.trim_start_matches('v'))
        .find(|word| {
            let mut parts = word.split('.');
            parts.clone().count() >= 2
                && parts.all(|part| !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit()))
        })
        .map(str::to_string)
}

fn compare_versions(left: &str, right: &str) -> Ordering {
    let numbers = |version: &str| -> Vec<u64> {
        version
            .split('.')
            .map(|part| part.parse().unwrap_or_default())
            .collect()
    };
    numbers(left).cmp(&numbers(right))
}

/// Where Google's installer and common package managers put `agy`.
fn installer_location(home: Option<&Path>) -> Option<PathBuf> {
    let user = home.map(|home| home.join(".local/bin/agy"));
    user.into_iter()
        .chain(["/opt/homebrew/bin/agy", "/usr/local/bin/agy"].map(PathBuf::from))
        .find(|candidate| candidate.is_file())
}

/// Runs `path arguments` and returns its standard output, or its standard
/// error when nothing was printed to standard output.
pub(crate) async fn run(path: &Path, arguments: &[&str]) -> Result<String, AntigravityError> {
    let mut command = tokio::process::Command::new(path);
    command
        .args(arguments)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let output = tokio::time::timeout(COMMAND_TIMEOUT, command.output())
        .await
        .map_err(|_| AntigravityError::TimedOut {
            path: path.to_path_buf(),
            arguments: arguments.join(" "),
            seconds: COMMAND_TIMEOUT.as_secs(),
        })?
        .map_err(|source| AntigravityError::Spawn {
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
