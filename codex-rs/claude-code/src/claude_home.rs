//! Read-only index of the sessions Claude Code stores on disk.
//!
//! Claude Code, from the CLI or the Claude app, writes each conversation to
//! `<home>/projects/<encoded project path>/<session id>.jsonl` and registers
//! running processes in `<home>/sessions/<pid>.json`. Azel reads both in place
//! and never writes to them: it changes a session only through `claude`, so
//! the same sessions keep working in Claude Code itself.
//!
//! Transcript records are an internal Claude Code format. Only the few fields
//! needed for a session list are read, and records or lines that do not match
//! are skipped rather than treated as errors.

use serde::Deserialize;
use serde_json::Value;
use std::fs;
use std::io;
use std::io::BufRead;
use std::path::Path;
use std::path::PathBuf;
use std::time::SystemTime;

/// Longest first prompt kept as a fallback session title, in characters.
const PROMPT_TITLE_CHARS: usize = 200;

/// The directory where Claude Code keeps its settings and sessions.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClaudeHome {
    root: PathBuf,
}

impl ClaudeHome {
    /// Returns `CLAUDE_CONFIG_DIR` when it is set, as Claude Code does, and
    /// `~/.claude` otherwise.
    pub fn locate() -> Option<Self> {
        std::env::var_os("CLAUDE_CONFIG_DIR")
            .filter(|dir| !dir.is_empty())
            .map(PathBuf::from)
            .or_else(|| dirs::home_dir().map(|home| home.join(".claude")))
            .map(Self::at)
    }

    /// Uses `root` as the Claude home.
    pub fn at(root: impl Into<PathBuf>) -> Self {
        Self { root: root.into() }
    }

    /// The Claude home directory.
    pub fn root(&self) -> &Path {
        &self.root
    }

    /// Lists stored sessions, most recently modified first. Subagent
    /// transcripts are part of their parent session and are not listed.
    ///
    /// # Errors
    ///
    /// Fails when a directory or transcript exists but cannot be read. A
    /// missing `projects` directory means there are no sessions.
    pub fn list_sessions(&self) -> io::Result<Vec<StoredSession>> {
        let mut sessions = self
            .transcripts()?
            .into_iter()
            .map(|(transcript, _)| StoredSession::read(transcript))
            .collect::<io::Result<Vec<_>>>()?;
        sessions.sort_by(|a, b| b.modified.cmp(&a.modified).then_with(|| a.id.cmp(&b.id)));
        Ok(sessions)
    }

    /// Lists every session transcript with its modification time, without
    /// reading it, so callers can cache summaries of unchanged transcripts.
    ///
    /// # Errors
    ///
    /// Fails when a directory exists but cannot be read.
    pub fn transcripts(&self) -> io::Result<Vec<(PathBuf, SystemTime)>> {
        let mut transcripts = Vec::new();
        for project in read_dir_if_present(&self.root.join("projects"))? {
            let project = project?;
            if !project.file_type()?.is_dir() {
                continue;
            }
            for entry in fs::read_dir(project.path())? {
                let entry = entry?;
                let path = entry.path();
                if entry.file_type()?.is_file()
                    && path
                        .extension()
                        .is_some_and(|extension| extension == "jsonl")
                {
                    transcripts.push((path, entry.metadata()?.modified()?));
                }
            }
        }
        Ok(transcripts)
    }

    /// Finds the transcript of a stored session by its ID.
    ///
    /// # Errors
    ///
    /// Fails when the `projects` directory exists but cannot be read.
    pub fn transcript_path(&self, session_id: &str) -> io::Result<Option<PathBuf>> {
        let file_name = format!("{session_id}.jsonl");
        for project in read_dir_if_present(&self.root.join("projects"))? {
            let candidate = project?.path().join(&file_name);
            if candidate.is_file() {
                return Ok(Some(candidate));
            }
        }
        Ok(None)
    }

    /// Lists the Claude Code processes registered as running.
    ///
    /// Entries can outlive a process that crashed, so treat them as hints.
    /// Only the `<pid>.json` registry files are read.
    ///
    /// # Errors
    ///
    /// Fails when the registry directory exists but cannot be read.
    pub fn running_sessions(&self) -> io::Result<Vec<RunningSession>> {
        let mut running = Vec::new();
        for entry in read_dir_if_present(&self.root.join("sessions"))? {
            let path = entry?.path();
            if path.extension().is_none_or(|extension| extension != "json") {
                continue;
            }
            let Ok(text) = fs::read_to_string(&path) else {
                continue;
            };
            if let Ok(session) = serde_json::from_str::<RunningSession>(&text) {
                running.push(session);
            }
        }
        running.sort_by_key(|session| session.pid);
        Ok(running)
    }
}

fn read_dir_if_present(path: &Path) -> io::Result<Vec<io::Result<fs::DirEntry>>> {
    match fs::read_dir(path) {
        Ok(entries) => Ok(entries.collect()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(error) => Err(error),
    }
}

/// A conversation Claude Code stored on disk.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredSession {
    pub id: String,
    pub transcript: PathBuf,
    /// The directory the session ran in.
    pub cwd: Option<PathBuf>,
    /// A title the user set with `/rename`.
    pub custom_title: Option<String>,
    /// A title Claude Code generated.
    pub ai_title: Option<String>,
    /// The first line of the first prompt the user typed.
    pub first_prompt: Option<String>,
    pub git_branch: Option<String>,
    /// The client that wrote the session, such as `cli`.
    pub entrypoint: Option<String>,
    /// The Claude Code release that last wrote to the session.
    pub claude_code_version: Option<String>,
    /// RFC 3339 timestamps of the first and last timed records.
    pub started_at: Option<String>,
    pub updated_at: Option<String>,
    /// Timestamp of the latest user prompt, excluding tool results and metadata.
    pub last_prompt_at: Option<String>,
    pub modified: SystemTime,
}

impl StoredSession {
    /// The best available title: the user's, then Claude Code's, then the first prompt.
    pub fn title(&self) -> Option<&str> {
        self.custom_title
            .as_deref()
            .or(self.ai_title.as_deref())
            .or(self.first_prompt.as_deref())
    }

    /// Summarizes one transcript.
    ///
    /// # Errors
    ///
    /// Fails when the transcript cannot be read.
    pub fn read(transcript: PathBuf) -> io::Result<Self> {
        let modified = fs::metadata(&transcript)?.modified()?;
        let id = transcript
            .file_stem()
            .map(|stem| stem.to_string_lossy().into_owned())
            .unwrap_or_default();
        let mut session = Self {
            id,
            transcript,
            cwd: None,
            custom_title: None,
            ai_title: None,
            first_prompt: None,
            git_branch: None,
            entrypoint: None,
            claude_code_version: None,
            started_at: None,
            updated_at: None,
            last_prompt_at: None,
            modified,
        };
        let reader = io::BufReader::new(fs::File::open(&session.transcript)?);
        for line in reader.lines() {
            // A running session may be partway through writing its last line.
            if let Ok(record) = serde_json::from_str::<Record>(&line?) {
                session.apply(record);
            }
        }
        Ok(session)
    }

    fn apply(&mut self, record: Record) {
        if let Some(timestamp) = &record.timestamp {
            self.started_at.get_or_insert_with(|| timestamp.clone());
            self.updated_at = Some(timestamp.clone());
        }
        if let Some(cwd) = record.cwd {
            self.cwd.get_or_insert_with(|| PathBuf::from(cwd));
        }
        if let Some(branch) = record.git_branch.filter(|branch| !branch.is_empty()) {
            self.git_branch = Some(branch);
        }
        if let Some(entrypoint) = record.entrypoint {
            self.entrypoint.get_or_insert(entrypoint);
        }
        if let Some(version) = record.version {
            self.claude_code_version = Some(version);
        }
        // Titles appear only on `custom-title` and `ai-title` records; the latest wins.
        if let Some(title) = record.custom_title {
            self.custom_title = Some(title);
        }
        if let Some(title) = record.ai_title {
            self.ai_title = Some(title);
        }
        if record.kind == "user"
            && !record.is_meta
            && !record.is_sidechain
            && let Some(prompt) = record.message.as_ref().and_then(typed_prompt)
        {
            if let Some(timestamp) = record.timestamp {
                self.last_prompt_at = Some(timestamp);
            }
            self.first_prompt.get_or_insert(prompt);
        }
    }
}

/// The fields of a transcript record that the session list needs.
#[derive(Deserialize)]
struct Record {
    #[serde(rename = "type", default)]
    kind: String,
    #[serde(default)]
    timestamp: Option<String>,
    #[serde(default)]
    cwd: Option<String>,
    #[serde(rename = "gitBranch", default)]
    git_branch: Option<String>,
    #[serde(default)]
    entrypoint: Option<String>,
    #[serde(default)]
    version: Option<String>,
    #[serde(rename = "isMeta", default)]
    is_meta: bool,
    #[serde(rename = "isSidechain", default)]
    is_sidechain: bool,
    #[serde(rename = "customTitle", default)]
    custom_title: Option<String>,
    #[serde(rename = "aiTitle", default)]
    ai_title: Option<String>,
    #[serde(default)]
    message: Option<Value>,
}

/// Reads every well-formed record of a transcript, in order.
///
/// A running session may be partway through writing its last line, and
/// records Azel cannot parse are skipped rather than treated as errors.
///
/// # Errors
///
/// Fails when the transcript cannot be opened or read.
pub fn read_transcript(path: &Path) -> io::Result<Vec<Value>> {
    let reader = io::BufReader::new(fs::File::open(path)?);
    let mut records = Vec::new();
    for line in reader.lines() {
        if let Ok(record @ Value::Object(_)) = serde_json::from_str::<Value>(&line?) {
            records.push(record);
        }
    }
    Ok(records)
}

/// Returns the first line of a prompt the user typed, skipping tool results
/// and the `<...>` wrappers Claude Code uses for commands and reminders.
fn typed_prompt(message: &Value) -> Option<String> {
    let text = match message.get("content")? {
        Value::String(text) => text.as_str(),
        Value::Array(blocks) => blocks.iter().find_map(|block| {
            (block.get("type").and_then(Value::as_str) == Some("text"))
                .then(|| block.get("text").and_then(Value::as_str))
                .flatten()
        })?,
        _ => return None,
    };
    let line = text.lines().map(str::trim).find(|line| !line.is_empty())?;
    if line.starts_with('<') {
        return None;
    }
    Some(line.chars().take(PROMPT_TITLE_CHARS).collect())
}

/// A Claude Code process registered as running.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct RunningSession {
    pub pid: u32,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    #[serde(default)]
    pub cwd: Option<PathBuf>,
    /// For example `busy` or `idle`.
    #[serde(default)]
    pub status: Option<String>,
    /// The session's display name, when it has one.
    #[serde(default)]
    pub name: Option<String>,
    /// For example `interactive`.
    #[serde(default)]
    pub kind: Option<String>,
    #[serde(default)]
    pub entrypoint: Option<String>,
    #[serde(default)]
    pub version: Option<String>,
}

#[cfg(test)]
#[path = "claude_home_tests.rs"]
mod tests;
