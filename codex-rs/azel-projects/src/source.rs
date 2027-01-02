//! Session IDs are unique only within a harness and its selected data store.
//! Both clients must produce the same keys for existing catalog memberships.

use serde_json::json;
use std::path::Path;

/// The store a native session ID came from. A remote home is in the server's
/// path syntax and must never be resolved on the client.
pub enum SessionSource<'a> {
    Codex(&'a Path),
    Claude(&'a Path),
    Antigravity(&'a Path),
    RemoteCodex { host: &'a str, home: &'a str },
}

impl SessionSource<'_> {
    /// The persisted JSON tuple used by both membership and import records.
    pub fn key(self) -> String {
        let (harness, path) = match self {
            Self::Codex(path) => ("codex", path),
            Self::Claude(path) => ("claude", path),
            Self::Antigravity(path) => ("antigravity", path),
            Self::RemoteCodex { host, home } => return json!(["codex", host, home]).to_string(),
        };
        // A harness may not have created its data directory yet.
        let home = path.canonicalize().unwrap_or_else(|_| path.to_owned());
        json!([harness, "local", home]).to_string()
    }
}
