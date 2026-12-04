//! Remembers that someone without a Codex sign-in chose to start with Claude
//! Code, so later launches open Claude Code instead of the sign-in screen.
//!
//! The choice is Azel's own state. It lives beside Azel's other files under
//! the Codex home, never in Codex's config or in Claude Code's store.

use std::io;
use std::path::Path;
use std::path::PathBuf;

#[derive(Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
struct StartupChoice {
    #[serde(default)]
    start_claude_without_codex_login: bool,
}

fn choice_path(codex_home: &Path) -> PathBuf {
    codex_home.join("azel").join("startup.json")
}

/// Whether the user chose to start with Claude Code while Codex is signed out.
///
/// A missing or unreadable record means no choice was made, so the sign-in
/// screen is shown again rather than guessing.
pub(super) async fn starts_with_claude(codex_home: &Path) -> bool {
    let path = choice_path(codex_home);
    let contents = match tokio::fs::read(&path).await {
        Ok(contents) => contents,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return false,
        Err(error) => {
            tracing::warn!("could not read {}: {error}", path.display());
            return false;
        }
    };
    match serde_json::from_slice::<StartupChoice>(&contents) {
        Ok(choice) => choice.start_claude_without_codex_login,
        Err(error) => {
            tracing::warn!("ignoring unreadable {}: {error}", path.display());
            false
        }
    }
}

/// Records the choice to start with Claude Code while Codex is signed out.
///
/// # Errors
///
/// Fails when Azel's directory under the Codex home cannot be written.
pub(super) async fn remember_claude(codex_home: &Path) -> io::Result<()> {
    let path = choice_path(codex_home);
    if let Some(directory) = path.parent() {
        tokio::fs::create_dir_all(directory).await?;
    }
    let choice = StartupChoice {
        start_claude_without_codex_login: true,
    };
    tokio::fs::write(&path, serde_json::to_vec_pretty(&choice)?).await
}

#[cfg(test)]
#[path = "startup_login_choice_tests.rs"]
mod tests;
