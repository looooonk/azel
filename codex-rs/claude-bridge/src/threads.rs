//! Presents stored Claude Code sessions as Codex threads, and keeps the
//! display data Azel adds to them (archive state and defaults) in Azel's own
//! store, never in `~/.claude`.

use azel_claude_code::StoredSession;
use codex_app_server_protocol::GitInfo;
use codex_app_server_protocol::SessionSource;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadHistoryMode;
use codex_app_server_protocol::ThreadStatus;
use codex_utils_absolute_path::AbsolutePathBuf;
use serde::Deserialize;
use serde::Serialize;
use std::collections::BTreeMap;
use std::collections::BTreeSet;
use std::io;
use std::path::Path;
use std::path::PathBuf;
use std::time::SystemTime;
use std::time::UNIX_EPOCH;

/// The model provider ID that marks a thread as a Claude Code session.
pub const CLAUDE_PROVIDER_ID: &str = "claude-code";

/// Azel's display data for Claude Code sessions.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct LocalStore {
    #[serde(default)]
    archived: BTreeSet<String>,
    #[serde(default)]
    // Kept in its original format for a deferred one-time project import.
    projects: BTreeMap<String, String>,
    /// Settings new sessions start with: the last ones the user chose.
    #[serde(default)]
    defaults: crate::ThreadSettings,
    #[serde(skip)]
    path: Option<PathBuf>,
}

impl LocalStore {
    /// Loads the store, starting empty when it does not exist yet.
    pub(crate) fn load(path: PathBuf) -> Self {
        let mut store = match std::fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes).unwrap_or_else(|error| {
                tracing::warn!("ignoring unreadable Claude session store: {error}");
                Self::default()
            }),
            Err(error) => {
                if error.kind() != io::ErrorKind::NotFound {
                    tracing::warn!("could not read the Claude session store: {error}");
                }
                Self::default()
            }
        };
        store.path = Some(path);
        store
    }

    pub(crate) fn is_archived(&self, id: &str) -> bool {
        self.archived.contains(id)
    }

    pub(crate) fn defaults(&self) -> &crate::ThreadSettings {
        &self.defaults
    }

    /// Records the settings new sessions start with.
    ///
    /// # Errors
    ///
    /// Fails when the store cannot be written.
    pub(crate) fn set_defaults(&mut self, defaults: crate::ThreadSettings) -> io::Result<()> {
        self.edit(|store| store.defaults = defaults)
    }

    pub(crate) fn set_archived(&mut self, id: &str, archived: bool) -> io::Result<()> {
        self.edit(|store| {
            if archived {
                store.archived.insert(id.to_owned());
            } else {
                store.archived.remove(id);
            }
        })
    }

    pub(crate) fn forget(&mut self, id: &str) -> io::Result<()> {
        self.edit(|store| {
            store.archived.remove(id);
            store.projects.remove(id);
        })
    }

    // Read under the writer lock so an archive/default edit cannot replace a newer
    // legacy project mapping with an old in-memory copy. Fail closed on malformed data.
    fn edit(&mut self, update: impl FnOnce(&mut Self)) -> io::Result<()> {
        let Some(path) = self.path.clone() else {
            update(self);
            return Ok(());
        };
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let lock = std::fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .open(path.with_extension("json.lock"))?;
        lock.lock()?;
        let mut latest: Self = match std::fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes)?,
            Err(err) if err.kind() == io::ErrorKind::NotFound => Self::default(),
            Err(err) => return Err(err),
        };
        latest.path = Some(path.clone());
        let previous = latest.clone();
        update(&mut latest);
        if latest != previous {
            let staging = path.with_extension(format!("{}.tmp", uuid::Uuid::new_v4()));
            std::fs::write(&staging, serde_json::to_vec_pretty(&latest)?)?;
            if let Err(err) = std::fs::rename(&staging, &path) {
                let _ = std::fs::remove_file(staging);
                return Err(err);
            }
        }
        *self = latest;
        Ok(())
    }
}

/// Builds the thread record for a stored session.
pub(crate) fn stored_thread(session: &StoredSession, fallback_cwd: &AbsolutePathBuf) -> Thread {
    let cwd = session
        .cwd
        .as_deref()
        .and_then(|cwd| AbsolutePathBuf::try_from(PathBuf::from(cwd)).ok())
        .unwrap_or_else(|| fallback_cwd.clone());
    let updated_at = session
        .updated_at
        .as_deref()
        .and_then(parse_timestamp)
        .unwrap_or_else(|| unix_seconds(session.modified));
    let created_at = session
        .started_at
        .as_deref()
        .and_then(parse_timestamp)
        .unwrap_or(updated_at);
    let name = session
        .custom_title
        .clone()
        .or_else(|| session.ai_title.clone());
    let mut thread = new_thread(&session.id, cwd, created_at);
    thread.preview = session.first_prompt.clone().unwrap_or_default();
    thread.name = name;
    thread.updated_at = updated_at;
    thread.recency_at = Some(
        session
            .last_prompt_at
            .as_deref()
            .and_then(parse_timestamp)
            .unwrap_or(created_at),
    );
    thread.path = Some(session.transcript.clone());
    thread.cli_version = session.claude_code_version.clone().unwrap_or_default();
    thread.originator = session.entrypoint.clone();
    thread.git_info = session.git_branch.clone().map(|branch| GitInfo {
        sha: None,
        branch: Some(branch),
        origin_url: None,
    });
    thread
}

/// The record of a session that has no transcript yet.
pub(crate) fn new_thread(id: &str, cwd: AbsolutePathBuf, created_at: i64) -> Thread {
    Thread {
        attached_to_thread_id: None,
        daybreak_program_propagation_enrolled: None,
        id: id.to_string(),
        environments: None,
        extra: None,
        session_id: id.to_string(),
        forked_from_id: None,
        parent_thread_id: None,
        preview: String::new(),
        ephemeral: false,
        section: None,
        section_entered_at: None,
        project_id: None,
        history_mode: ThreadHistoryMode::Legacy,
        model_provider: CLAUDE_PROVIDER_ID.to_string(),
        model: None,
        reasoning_effort: None,
        created_at,
        updated_at: created_at,
        recency_at: Some(created_at),
        status: ThreadStatus::NotLoaded,
        path: None,
        cwd: cwd.into(),
        cli_version: String::new(),
        originator: Some("azel".to_string()),
        source: SessionSource::Cli,
        can_accept_direct_input: Some(true),
        thread_source: None,
        agent_nickname: None,
        agent_role: None,
        git_info: None,
        name: None,
        daybreak_enabled: None,
        turns: Vec::new(),
    }
}

/// Whether a session matches a case-insensitive search of its title and prompt.
pub(crate) fn matches_search(thread: &Thread, term: &str) -> bool {
    let term = term.to_lowercase();
    [thread.name.as_deref(), Some(thread.preview.as_str())]
        .into_iter()
        .flatten()
        .any(|text| text.to_lowercase().contains(&term))
}

fn parse_timestamp(stamp: &str) -> Option<i64> {
    chrono::DateTime::parse_from_rfc3339(stamp)
        .ok()
        .map(|stamp| stamp.timestamp())
}

fn unix_seconds(time: SystemTime) -> i64 {
    time.duration_since(UNIX_EPOCH)
        .map(|elapsed| i64::try_from(elapsed.as_secs()).unwrap_or(i64::MAX))
        .unwrap_or_default()
}

/// Deletes a stored session's transcript and its subagent transcripts.
///
/// Claude Code has no delete command, so this is the one change Azel makes to
/// `~/.claude`, and only when the user deletes the session.
///
/// # Errors
///
/// Fails when the files exist but cannot be removed.
pub(crate) fn delete_transcript(transcript: &Path) -> io::Result<()> {
    delete_folder(&transcript.with_extension(""))?;
    match std::fs::remove_file(transcript) {
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        result => result,
    }
}

/// Removes a folder and everything in it; a missing folder is not an error.
///
/// # Errors
///
/// Fails when the folder exists but cannot be removed.
pub(crate) fn delete_folder(folder: &Path) -> io::Result<()> {
    match std::fs::remove_dir_all(folder) {
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        result => result,
    }
}

#[cfg(test)]
#[path = "threads_tests.rs"]
mod tests;
