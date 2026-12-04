//! Presents stored Claude Code sessions as Codex threads, and keeps the
//! display data Azel adds to them (archive state, defaults, and what the user
//! chose for each session) in Azel's own store, never in `~/.claude`.
//!
//! Every Azel window shares the store file. Reads take the latest file, and
//! edits apply one change to the latest file under a lock, so windows never
//! overwrite each other with what they loaded at startup.

use azel_claude_code::StoredSession;
use azel_claude_code::protocol::PermissionMode;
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
    /// What the user chose for individual sessions, by session ID.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    sessions: BTreeMap<String, SessionChoices>,
    // A window on a newer version can write additional records to this store.
    #[serde(flatten)]
    extra: BTreeMap<String, serde_json::Value>,
    #[serde(skip)]
    path: Option<PathBuf>,
}

/// What Azel remembers about one session, so reopening it does not fall back
/// to choices made in other sessions.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct SessionChoices {
    /// The permission mode the user last chose in this session.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) permission_mode: Option<PermissionMode>,
    /// Directories besides the working directory that the session may use.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub(crate) additional_dirs: Vec<PathBuf>,
}

impl LocalStore {
    /// Loads the store, starting empty when it does not exist yet.
    pub(crate) fn load(path: PathBuf) -> Self {
        let mut store = Self {
            path: Some(path),
            ..Self::default()
        };
        store.refresh();
        store
    }

    /// Takes the latest store file, which another Azel window may have
    /// edited. A file that cannot be read leaves the store as it was.
    pub(crate) fn refresh(&mut self) {
        let Some(path) = self.path.clone() else {
            return;
        };
        let latest = match std::fs::read(&path) {
            Ok(bytes) => serde_json::from_slice::<Self>(&bytes).map_err(io::Error::from),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(Self::default()),
            Err(error) => Err(error),
        };
        match latest {
            Ok(latest) => {
                *self = Self {
                    path: Some(path),
                    ..latest
                }
            }
            Err(error) => tracing::warn!("could not read the Claude session store: {error}"),
        }
    }

    pub(crate) fn is_archived(&self, id: &str) -> bool {
        self.archived.contains(id)
    }

    pub(crate) fn defaults(&self) -> &crate::ThreadSettings {
        &self.defaults
    }

    /// What the user chose for a session; nothing for one Azel never changed.
    pub(crate) fn session(&self, id: &str) -> SessionChoices {
        self.sessions.get(id).cloned().unwrap_or_default()
    }

    /// Applies the settings the user just changed to the ones new sessions
    /// start with, leaving the other settings as the latest store has them.
    ///
    /// # Errors
    ///
    /// Fails when the store cannot be written.
    pub(crate) fn merge_defaults(&mut self, update: crate::ThreadSettings) -> io::Result<()> {
        self.edit(|store| {
            store.defaults = crate::host::merge_settings(store.defaults.clone(), update);
        })
    }

    /// Changes what a session remembers, forgetting it once nothing is left.
    ///
    /// # Errors
    ///
    /// Fails when the store cannot be written.
    pub(crate) fn update_session(
        &mut self,
        id: &str,
        update: impl FnOnce(&mut SessionChoices),
    ) -> io::Result<()> {
        self.edit(|store| {
            let mut choices = store.session(id);
            update(&mut choices);
            if choices == SessionChoices::default() {
                store.sessions.remove(id);
            } else {
                store.sessions.insert(id.to_owned(), choices);
            }
        })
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
            store.sessions.remove(id);
        })
    }

    // Read under the writer lock so an edit changes the latest file rather than
    // replacing it with an old in-memory copy. A damaged file is set aside, not
    // overwritten, and editing continues from what this window last read.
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
        let mut needs_repair = false;
        let mut latest: Self = match std::fs::read(&path) {
            Ok(bytes) => match serde_json::from_slice(&bytes) {
                Ok(latest) => latest,
                Err(error) => {
                    let damaged =
                        path.with_extension(format!("json.damaged-{}", uuid::Uuid::new_v4()));
                    std::fs::copy(&path, &damaged)?;
                    needs_repair = true;
                    tracing::warn!(
                        "the Claude session store was damaged ({error}); kept it as {}",
                        damaged.display()
                    );
                    self.clone()
                }
            },
            Err(err) if err.kind() == io::ErrorKind::NotFound => Self::default(),
            Err(err) => return Err(err),
        };
        latest.path = Some(path.clone());
        let previous = latest.clone();
        update(&mut latest);
        if needs_repair || latest != previous {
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
/// Claude Code has no delete command, so Azel removes a session's files
/// itself: here when the user deletes the session, and in
/// [`delete_side_chat_folder`] when a side chat closes. It makes no other
/// change to `~/.claude`.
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

/// Removes the folder Claude Code keeps for a side chat.
///
/// Claude Code stores no transcript of a side chat, but it still records each
/// subagent the chat runs in a folder named after the chat, beside the
/// transcript the chat was copied from. The chat is never listed and cannot
/// be reopened, so nothing else would ever remove that folder.
///
/// Only a folder is removed. Anything else at that path, such as a link, is
/// not what Claude Code makes there, so it stays, and so does what it points
/// to. A missing folder is not an error: a side chat that ran no subagent has
/// none.
///
/// # Errors
///
/// Fails when the folder exists but cannot be removed.
pub(crate) fn delete_side_chat_folder(folder: &Path) -> io::Result<()> {
    match std::fs::symlink_metadata(folder) {
        Ok(found) if found.is_dir() => delete_folder(folder),
        Ok(_) => Ok(()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error),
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
