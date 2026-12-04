//! Read-only index of the sessions Claude Code stores on disk.
//!
//! Claude Code, from the CLI or the Claude app, writes each conversation to
//! `<home>/projects/<encoded project path>/<session id>.jsonl` and registers
//! running processes in `<home>/sessions/<pid>.json`. Azel reads both in place
//! and never writes to them: it changes a session only through `claude`, so
//! the same sessions keep working in Claude Code itself.
//!
//! Transcript records are an internal Claude Code format. Only the few fields
//! needed for a session list are read, and records, lines, or folders that
//! cannot be read are skipped rather than treated as errors, so one damaged
//! session never hides the others.

use crate::transcript::Record;
use crate::transcript::read_lines;
use serde::Deserialize;
use std::fs;
use std::io;
use std::io::Seek;
use std::path::Path;
use std::path::PathBuf;
use std::time::SystemTime;

/// The directory where Claude Code keeps its settings and sessions.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClaudeHome {
    root: PathBuf,
}

impl ClaudeHome {
    /// Returns `CLAUDE_CONFIG_DIR` when it is set, as Claude Code does, and
    /// `~/.claude` otherwise.
    pub fn locate() -> Option<Self> {
        Self::configured_root()
            .or_else(|| dirs::home_dir().map(|home| home.join(".claude")))
            .map(Self::at)
    }

    /// Resolve an override before a child changes into its session directory.
    pub(crate) fn configured_root() -> Option<PathBuf> {
        let dir = std::env::var_os("CLAUDE_CONFIG_DIR").filter(|dir| !dir.is_empty())?;
        std::path::absolute(dir).ok()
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
    /// Fails when the `projects` directory exists but cannot be read. A
    /// missing one means there are no sessions, and a transcript that cannot
    /// be read is left out.
    pub fn list_sessions(&self) -> io::Result<Vec<StoredSession>> {
        let mut sessions: Vec<StoredSession> = self
            .transcripts()?
            .into_iter()
            .filter_map(|transcript| match StoredSession::read(transcript.path) {
                Ok(session) => Some(session),
                Err(error) => {
                    tracing::debug!("skipping an unreadable Claude Code transcript: {error}");
                    None
                }
            })
            .collect();
        sessions.sort_by(|a, b| b.modified.cmp(&a.modified).then_with(|| a.id.cmp(&b.id)));
        Ok(sessions)
    }

    /// Lists every session transcript with its size and modification time,
    /// without reading it, so callers can cache summaries of unchanged
    /// transcripts.
    ///
    /// # Errors
    ///
    /// Fails when the `projects` directory exists but cannot be read. A
    /// project folder or entry that cannot be read is left out.
    pub fn transcripts(&self) -> io::Result<Vec<TranscriptFile>> {
        let mut transcripts = Vec::new();
        for project in self.project_folders()? {
            let entries = match fs::read_dir(&project) {
                Ok(entries) => entries,
                Err(error) => {
                    tracing::debug!("skipping {}: {error}", project.display());
                    continue;
                }
            };
            for entry in entries.filter_map(Result::ok) {
                let path = entry.path();
                if path
                    .extension()
                    .is_none_or(|extension| extension != "jsonl")
                {
                    continue;
                }
                // Following links matches what opening the transcript reads.
                let Ok(metadata) = fs::metadata(&path) else {
                    continue;
                };
                if let (true, Ok(modified)) = (metadata.is_file(), metadata.modified()) {
                    transcripts.push(TranscriptFile {
                        path,
                        modified,
                        len: metadata.len(),
                        #[cfg(unix)]
                        identity: {
                            use std::os::unix::fs::MetadataExt;
                            (metadata.dev(), metadata.ino())
                        },
                    });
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
        Ok(self
            .project_folders()?
            .into_iter()
            .map(|project| project.join(&file_name))
            .find(|candidate| candidate.is_file()))
    }

    /// The folders under `projects`, one per working directory.
    fn project_folders(&self) -> io::Result<Vec<PathBuf>> {
        Ok(read_dir_if_present(&self.root.join("projects"))?
            .into_iter()
            .filter_map(Result::ok)
            .map(|project| project.path())
            .filter(|project| project.is_dir())
            .collect())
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

/// A session transcript on disk, as listed without reading it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TranscriptFile {
    pub path: PathBuf,
    pub modified: SystemTime,
    /// The transcript's size in bytes.
    pub len: u64,
    #[cfg(unix)]
    identity: (u64, u64),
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
        let mut scan = SessionScan::new(transcript);
        scan.refresh()?;
        Ok(scan.session)
    }

    fn apply(&mut self, record: Record<'_>) {
        if let Some(timestamp) = &record.timestamp {
            self.started_at.get_or_insert_with(|| timestamp.to_string());
            self.updated_at = Some(timestamp.to_string());
        }
        if let Some(cwd) = &record.cwd {
            self.cwd.get_or_insert_with(|| PathBuf::from(&**cwd));
        }
        if let Some(branch) = record.git_branch.as_deref()
            && !branch.is_empty()
            && self.git_branch.as_deref() != Some(branch)
        {
            self.git_branch = Some(branch.to_string());
        }
        if let Some(entrypoint) = &record.entrypoint {
            self.entrypoint
                .get_or_insert_with(|| entrypoint.to_string());
        }
        if let Some(version) = record.version.as_deref()
            && self.claude_code_version.as_deref() != Some(version)
        {
            self.claude_code_version = Some(version.to_string());
        }
        if record.kind == "user"
            && !record.is_meta
            && !record.is_sidechain
            && (self.first_prompt.is_none() || record.timestamp.is_some())
            && let Some(prompt) = record.typed_prompt()
        {
            if let Some(timestamp) = &record.timestamp {
                self.last_prompt_at = Some(timestamp.to_string());
            }
            self.first_prompt.get_or_insert(prompt);
        }
        // Titles appear only on `custom-title` and `ai-title` records; the latest wins.
        if let Some(title) = record.custom_title {
            self.custom_title = Some(title);
        }
        if let Some(title) = record.ai_title {
            self.ai_title = Some(title);
        }
    }
}

/// A session summary that is brought up to date by reading only what Claude
/// Code appended to the transcript since the last read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionScan {
    session: StoredSession,
    /// Where the next read starts: the end of the last complete record.
    offset: u64,
    length: u64,
    #[cfg(unix)]
    identity: Option<(u64, u64)>,
}

impl SessionScan {
    /// Prepares to summarize `transcript`, without reading it yet.
    pub fn new(transcript: PathBuf) -> Self {
        let id = transcript
            .file_stem()
            .map(|stem| stem.to_string_lossy().into_owned())
            .unwrap_or_default();
        Self {
            session: StoredSession {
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
                modified: SystemTime::UNIX_EPOCH,
            },
            offset: 0,
            length: 0,
            #[cfg(unix)]
            identity: None,
        }
    }

    /// The summary as of the last [`SessionScan::refresh`].
    pub fn session(&self) -> &StoredSession {
        &self.session
    }

    /// Reads the records appended since the last refresh, or the whole
    /// transcript when the file was replaced, truncated, or rewritten in place.
    ///
    /// # Errors
    ///
    /// Fails when the transcript cannot be opened or read. The summary then
    /// stays as it was.
    pub fn refresh(&mut self) -> io::Result<&StoredSession> {
        let mut file = fs::File::open(&self.session.transcript)?;
        let metadata = file.metadata()?;
        let modified = metadata.modified()?;
        #[cfg(unix)]
        let identity = {
            use std::os::unix::fs::MetadataExt;
            (metadata.dev(), metadata.ino())
        };
        #[cfg(unix)]
        let replaced = self.identity.is_some_and(|old| old != identity);
        #[cfg(not(unix))]
        let replaced = false;

        let restart = replaced
            || metadata.len() < self.length
            || (metadata.len() == self.length && modified != self.session.modified);
        let (mut session, offset) = if restart {
            (Self::new(self.session.transcript.clone()).session, 0)
        } else {
            (self.session.clone(), self.offset)
        };
        file.seek(io::SeekFrom::Start(offset))?;
        let bytes = read_lines(io::BufReader::new(file), |line| {
            serde_json::from_str::<Record<'_>>(line)
                .map(|record| session.apply(record))
                .is_ok()
        })?;
        session.modified = modified;
        self.session = session;
        self.offset = offset + bytes;
        self.length = metadata.len();
        #[cfg(unix)]
        {
            self.identity = Some(identity);
        }
        Ok(&self.session)
    }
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
