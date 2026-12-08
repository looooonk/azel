//! Presents Antigravity conversations as Codex threads.

use azel_antigravity::protocol::SessionInfo;
use codex_app_server_protocol::SessionSource;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadHistoryMode;
use codex_app_server_protocol::ThreadStatus;
use codex_app_server_protocol::Turn;
use codex_utils_absolute_path::AbsolutePathBuf;

/// The model provider ID that marks a thread as an Antigravity conversation.
pub const ANTIGRAVITY_PROVIDER_ID: &str = "antigravity";

/// An Antigravity conversation as a thread, with its turns when read.
#[derive(Debug, Clone, PartialEq)]
pub struct AntigravityThread {
    pub thread: Thread,
    pub turns: Vec<Turn>,
}

/// A thread for an Antigravity conversation, before anything is known about
/// its content.
pub(crate) fn new_thread(
    id: &str,
    cwd: AbsolutePathBuf,
    updated_at: i64,
    cli_version: &str,
) -> Thread {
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
        model_provider: ANTIGRAVITY_PROVIDER_ID.to_string(),
        model: None,
        reasoning_effort: None,
        created_at: updated_at,
        updated_at,
        recency_at: Some(updated_at),
        status: ThreadStatus::NotLoaded,
        path: None,
        cwd: cwd.into(),
        cli_version: cli_version.to_string(),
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

/// A listed conversation as a thread. Returns `None` for one whose working
/// directory is not an absolute path.
pub(crate) fn listed_thread(info: &SessionInfo, cli_version: &str) -> Option<Thread> {
    if !std::path::Path::new(&info.cwd).is_absolute() {
        return None;
    }
    let cwd = AbsolutePathBuf::from_absolute_path(&info.cwd).ok()?;
    let updated_at = info
        .updated_at
        .as_deref()
        .and_then(parse_timestamp)
        .unwrap_or_default();
    let mut thread = new_thread(&info.session_id, cwd, updated_at, cli_version);
    if let Some(title) = info.title.as_ref().filter(|title| !title.trim().is_empty()) {
        thread.name = Some(title.clone());
        thread.preview = title.clone();
    }
    Some(thread)
}

/// Whether a thread matches a case-insensitive search of its title.
pub(crate) fn matches_search(thread: &Thread, term: &str) -> bool {
    let term = term.to_lowercase();
    [thread.name.as_deref(), Some(thread.preview.as_str())]
        .into_iter()
        .flatten()
        .any(|text| text.to_lowercase().contains(&term))
}

/// Whether a conversation belongs to a working directory.
pub(crate) fn in_directory(info: &SessionInfo, cwd: &AbsolutePathBuf) -> bool {
    std::path::Path::new(&info.cwd) == cwd.as_path()
}

fn parse_timestamp(stamp: &str) -> Option<i64> {
    chrono::DateTime::parse_from_rfc3339(stamp)
        .ok()
        .map(|time| time.timestamp())
}

#[cfg(test)]
#[path = "threads_tests.rs"]
mod tests;
