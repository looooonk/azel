//! Errors from the Antigravity CLI, worded so a person can act on them.

use std::path::PathBuf;

/// The ACP error code Antigravity uses when no credentials are cached.
const AUTH_REQUIRED_CODE: i64 = -32000;
/// The ACP error code Antigravity uses for an unknown session.
const UNKNOWN_SESSION_CODE: i64 = -32002;
/// JSON-RPC's code for invalid parameters, such as a model the account lacks.
const INVALID_PARAMS_CODE: i64 = -32602;

/// Something went wrong while running or talking to `agy`.
#[derive(Debug, thiserror::Error)]
pub enum AntigravityError {
    #[error(
        "the Antigravity CLI (agy) is not installed; install it with \
         `curl -fsSL https://antigravity.google/cli/install.sh | bash`, then sign in by running `agy`"
    )]
    NotInstalled,
    #[error("agy {version} at {path} has no ACP server; update it with `agy update`", path = path.display())]
    NoAcp { path: PathBuf, version: String },
    #[error(
        "Full Access needs a newer Antigravity CLI than {version}. Run `agy update` and try again."
    )]
    NoFullAccess { version: String },
    #[error("could not read the version of {path}: {output}", path = path.display())]
    UnrecognizedVersion { path: PathBuf, output: String },
    #[error("`{path} {arguments}` did not answer within {seconds} seconds", path = path.display())]
    TimedOut {
        path: PathBuf,
        arguments: String,
        seconds: u64,
    },
    #[error("could not start {path}: {source}", path = path.display())]
    Spawn {
        path: PathBuf,
        #[source]
        source: std::io::Error,
    },
    #[error("Antigravity stopped unexpectedly{}", detail(.stderr))]
    Closed { stderr: Option<String> },
    #[error("{}", .0.user_message())]
    Rpc(RpcError),
    #[error("unexpected answer from Antigravity: {0}")]
    Protocol(String),
    #[error("Antigravity did not report your quota: {0}")]
    Quota(String),
    #[error("could not talk to Antigravity: {0}")]
    Io(#[from] std::io::Error),
}

impl AntigravityError {
    /// The JSON-RPC error Antigravity returned, if that is what failed.
    pub fn rpc(&self) -> Option<&RpcError> {
        match self {
            Self::Rpc(error) => Some(error),
            _ => None,
        }
    }

    /// Whether the agent's process is gone, so a new one is needed.
    pub fn is_closed(&self) -> bool {
        matches!(self, Self::Closed { .. })
    }
}

fn detail(stderr: &Option<String>) -> String {
    match stderr.as_deref().map(str::trim) {
        Some(text) if !text.is_empty() => format!(": {text}"),
        _ => String::new(),
    }
}

/// A JSON-RPC error object from `agy acp`.
#[derive(Debug, Clone, PartialEq)]
pub struct RpcError {
    pub code: i64,
    pub message: String,
    pub data: Option<serde_json::Value>,
}

/// What an [`RpcError`] means for the person using Azel.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RpcErrorKind {
    /// No cached Google sign-in.
    AuthRequired,
    /// The account's quota or rate limit stopped the request.
    Quota,
    /// The session does not exist in this Antigravity installation.
    UnknownSession,
    /// The request named something Antigravity does not offer, such as a
    /// model or thinking level the account lacks.
    InvalidParams,
    Other,
}

impl RpcError {
    pub fn kind(&self) -> RpcErrorKind {
        let message = self.message.to_ascii_lowercase();
        let data = self
            .data
            .as_ref()
            .map(|data| data.to_string().to_ascii_lowercase())
            .unwrap_or_default();
        let mentions = |needle: &str| message.contains(needle) || data.contains(needle);
        if self.code == AUTH_REQUIRED_CODE && mentions("auth") {
            RpcErrorKind::AuthRequired
        } else if mentions("quota")
            || mentions("resource_exhausted")
            || mentions("rate limit")
            || mentions("credits")
        {
            RpcErrorKind::Quota
        } else if self.code == UNKNOWN_SESSION_CODE {
            RpcErrorKind::UnknownSession
        } else if self.code == INVALID_PARAMS_CODE {
            RpcErrorKind::InvalidParams
        } else {
            RpcErrorKind::Other
        }
    }

    /// The error with what to do about it.
    pub fn user_message(&self) -> String {
        let message = self.message.trim();
        match self.kind() {
            RpcErrorKind::AuthRequired => format!(
                "Antigravity needs you to sign in ({message}). Run `agy` in a terminal, \
                 sign in with Google, and try again."
            ),
            RpcErrorKind::Quota => format!(
                "Antigravity stopped because of your account's quota: {message}. \
                 Check it with `agy usage`."
            ),
            RpcErrorKind::UnknownSession => {
                format!("Antigravity no longer has this conversation: {message}")
            }
            RpcErrorKind::InvalidParams => format!("Antigravity did not accept this: {message}"),
            RpcErrorKind::Other => format!("Antigravity reported an error: {message}"),
        }
    }
}

#[cfg(test)]
#[path = "error_tests.rs"]
mod tests;
