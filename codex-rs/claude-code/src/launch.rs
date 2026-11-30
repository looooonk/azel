//! Command-line arguments for a headless Claude Code session.

use crate::protocol::PermissionMode;
use std::ffi::OsString;
use std::path::Path;
use std::path::PathBuf;

/// Arguments every Azel session needs: stream-json on both ends, partial
/// messages for live display, and permission prompts answered by the host.
const HEADLESS_ARGUMENTS: &[&str] = &[
    "--print",
    "--input-format",
    "stream-json",
    "--output-format",
    "stream-json",
    "--verbose",
    "--include-partial-messages",
    "--permission-prompt-tool",
    "stdio",
];

/// Which conversation a session continues.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Origin {
    New,
    NewWithId(String),
    Resume(String),
    Fork(String),
}

/// A settings file Claude Code may load.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SettingSource {
    /// `~/.claude/settings.json`.
    User,
    /// `.claude/settings.json` in the project.
    Project,
    /// `.claude/settings.local.json` in the project.
    Local,
}

impl SettingSource {
    fn as_str(self) -> &'static str {
        match self {
            Self::User => "user",
            Self::Project => "project",
            Self::Local => "local",
        }
    }
}

/// How to start a Claude Code session. Unset options keep Claude Code's own
/// defaults, so sessions behave as they do in a terminal.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionLaunch {
    cwd: PathBuf,
    origin: Origin,
    model: Option<String>,
    effort: Option<String>,
    permission_mode: Option<PermissionMode>,
    setting_sources: Option<Vec<SettingSource>>,
}

impl SessionLaunch {
    /// Starts a new conversation in `cwd`.
    pub fn new(cwd: impl Into<PathBuf>) -> Self {
        Self {
            cwd: cwd.into(),
            origin: Origin::New,
            model: None,
            effort: None,
            permission_mode: None,
            setting_sources: None,
        }
    }

    /// Starts a new conversation with a caller-chosen session ID (a UUID).
    pub fn with_session_id(mut self, session_id: impl Into<String>) -> Self {
        self.origin = Origin::NewWithId(session_id.into());
        self
    }

    /// Continues an existing conversation under its own ID.
    pub fn resume(mut self, session_id: impl Into<String>) -> Self {
        self.origin = Origin::Resume(session_id.into());
        self
    }

    /// Copies an existing conversation into a new session ID and continues the copy.
    pub fn fork(mut self, session_id: impl Into<String>) -> Self {
        self.origin = Origin::Fork(session_id.into());
        self
    }

    /// Selects a model by alias or full name, such as `haiku`.
    pub fn model(mut self, model: impl Into<String>) -> Self {
        self.model = Some(model.into());
        self
    }

    /// Selects an effort level, such as `low`.
    pub fn effort(mut self, effort: impl Into<String>) -> Self {
        self.effort = Some(effort.into());
        self
    }

    /// Starts the session in a specific permission mode.
    pub fn permission_mode(mut self, mode: PermissionMode) -> Self {
        self.permission_mode = Some(mode);
        self
    }

    /// Loads only the given settings files, for example to isolate tests from
    /// the user's own hooks and permission rules.
    pub fn setting_sources(mut self, sources: impl IntoIterator<Item = SettingSource>) -> Self {
        self.setting_sources = Some(sources.into_iter().collect());
        self
    }

    /// The directory the session runs in.
    pub fn cwd(&self) -> &Path {
        &self.cwd
    }

    /// The arguments to pass to `claude`.
    pub fn arguments(&self) -> Vec<OsString> {
        let mut arguments: Vec<OsString> = HEADLESS_ARGUMENTS.iter().map(OsString::from).collect();
        let mut push = |flag: &str, value: &str| {
            arguments.push(flag.into());
            arguments.push(value.into());
        };
        match &self.origin {
            Origin::New => {}
            Origin::NewWithId(session_id) => push("--session-id", session_id),
            Origin::Resume(session_id) => push("--resume", session_id),
            Origin::Fork(session_id) => push("--resume", session_id),
        }
        if let Some(model) = &self.model {
            push("--model", model);
        }
        if let Some(effort) = &self.effort {
            push("--effort", effort);
        }
        if let Some(mode) = &self.permission_mode {
            push("--permission-mode", mode.as_str());
        }
        if let Some(sources) = &self.setting_sources {
            let joined: Vec<&str> = sources.iter().map(|source| source.as_str()).collect();
            push("--setting-sources", &joined.join(","));
        }
        if matches!(self.origin, Origin::Fork(_)) {
            arguments.push("--fork-session".into());
        }
        arguments
    }
}

#[cfg(test)]
#[path = "launch_tests.rs"]
mod tests;
