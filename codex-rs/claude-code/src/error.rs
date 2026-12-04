use crate::version::ClaudeCodeVersion;
use std::path::PathBuf;

/// Failures while locating, checking, or driving the Claude Code binary.
#[derive(Debug, thiserror::Error)]
pub enum ClaudeCodeError {
    /// No `claude` executable was found on `PATH` or in the standard install locations.
    #[error("Claude Code is not installed; install it and sign in with `claude auth login`")]
    NotInstalled,

    /// The executable could not be started.
    #[error("failed to run Claude Code at {path}: {source}")]
    Spawn {
        path: PathBuf,
        #[source]
        source: std::io::Error,
    },

    /// The directory a session should run in is missing or cannot be entered.
    #[error("the working directory {path} is not available: {source}")]
    WorkingDirectory {
        path: PathBuf,
        #[source]
        source: std::io::Error,
    },

    /// A probe command did not finish in time.
    #[error("`{path} {argument}` did not finish within {seconds} seconds")]
    ProbeTimedOut {
        path: PathBuf,
        argument: &'static str,
        seconds: u64,
    },

    /// `claude --version` printed something other than a version.
    #[error("could not read the Claude Code version from {path}: {output:?}")]
    UnrecognizedVersion { path: PathBuf, output: String },

    /// The installed release is older than Azel supports.
    #[error("Claude Code {found} is too old; Azel needs {minimum} or newer (run `claude update`)")]
    UnsupportedVersion {
        found: ClaudeCodeVersion,
        minimum: ClaudeCodeVersion,
    },

    /// Claude Code answered a control request with an error.
    #[error("Claude Code rejected the `{subtype}` request: {error}")]
    ControlFailed {
        subtype: &'static str,
        error: String,
    },

    /// Claude Code did not answer a control request in time.
    #[error("Claude Code did not answer the `{subtype}` request in time")]
    ControlTimedOut { subtype: &'static str },

    /// The session's process exited or closed its streams.
    #[error("the Claude Code session ended{}", stderr_suffix(stderr))]
    SessionClosed { stderr: String },

    /// Claude Code sent something that breaks the stream-json contract.
    #[error("unexpected Claude Code output: {0}")]
    Protocol(String),

    /// Waiting for or stopping the process failed.
    #[error("Claude Code process error: {0}")]
    Io(#[source] std::io::Error),
}

fn stderr_suffix(stderr: &str) -> String {
    if stderr.trim().is_empty() {
        String::new()
    } else {
        format!(": {}", stderr.trim())
    }
}
