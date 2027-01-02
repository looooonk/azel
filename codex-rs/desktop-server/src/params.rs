//! Shared desktop wire types. Each bridge supplies its own model and
//! permission choices. Claude parses UUIDs and Antigravity accepts opaque IDs.

use anyhow::Context;
use anyhow::Result;
use anyhow::ensure;
use codex_app_server_protocol::UserInput;
use codex_utils_absolute_path::AbsolutePathBuf;
use serde::Deserialize;
use serde_json::Value;
use std::path::PathBuf;
use uuid::Uuid;

// Keep the original type names in diagnostics for malformed JSON-RPC parameters.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", expecting = "struct Start")]
pub(crate) struct ThreadStart<Choices> {
    pub(crate) cwd: PathBuf,
    #[serde(default)]
    pub(crate) workspace_roots: Vec<PathBuf>,
    #[serde(flatten)]
    pub(crate) choices: Choices,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", expecting = "struct Turn")]
pub(crate) struct TurnStart<Id, Choices> {
    pub(crate) thread_id: Id,
    pub(crate) input: Vec<UserInput>,
    pub(crate) client_user_message_id: Option<String>,
    #[serde(flatten)]
    pub(crate) choices: Choices,
}

pub(crate) fn working_directory(path: PathBuf) -> Result<AbsolutePathBuf> {
    let dir = AbsolutePathBuf::from_absolute_path_checked(path)?;
    ensure!(dir.is_dir(), "working directory does not exist");
    Ok(dir)
}

/// Both new turns and steers get an ID for matching the client's prompt to its echo.
pub(crate) fn client_message_id(input: &[UserInput], id: Option<String>) -> Result<String> {
    ensure!(!input.is_empty(), "turn input is empty");
    Ok(id.unwrap_or_else(|| Uuid::new_v4().to_string()))
}

pub(crate) fn string<'a>(params: &'a Value, field: &str) -> Result<&'a str> {
    params[field]
        .as_str()
        .with_context(|| format!("expected a string for {field}"))
}
