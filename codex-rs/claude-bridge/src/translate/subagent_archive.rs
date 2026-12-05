//! Finished subagents of a session Claude Code keeps no transcript of.
//!
//! Such a session, a side chat, is the only holder of its subagents' work, so
//! none of it may be dropped while the chat is open. Keeping every finished
//! subagent's turns in memory would grow without bound over a long chat, so
//! the ones that finished longest ago move here. Their turns go to one
//! temporary file. What stays in memory is where each one lies in that file
//! and the little the agent view lists: when it ran, how it ended, and what it
//! told other agents.
//!
//! The file has no name on disk. It never appears in Claude Code's store, and
//! the system frees it when the session closes or the process ends, however
//! that happens.

use super::SubagentRecord;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::Turn;
use codex_app_server_protocol::TurnItemsView;
use std::collections::HashMap;
use std::fs::File;
use std::io;
use std::io::Read;
use std::io::Seek;
use std::io::SeekFrom;
use std::io::Write;

/// The archived subagents of one session.
#[derive(Default)]
pub(super) struct SubagentArchive {
    /// Created when the first subagent is archived.
    file: Option<File>,
    /// Where the next subagent's turns go.
    end: u64,
    /// In the order they were archived, parents before children.
    entries: Vec<Entry>,
    /// The position in `entries` of each thread ID.
    by_thread: HashMap<String, usize>,
}

struct Entry {
    /// The subagent's record with only the turns' agent messages.
    outline: SubagentRecord,
    /// Where its turns start in the file, and how many bytes they take.
    offset: u64,
    len: usize,
}

impl SubagentArchive {
    /// Moves a finished subagent and the subagents below it out of memory.
    ///
    /// # Errors
    ///
    /// Fails when their turns cannot be written. Nothing is archived then.
    pub(super) fn store(&mut self, records: Vec<SubagentRecord>) -> io::Result<()> {
        // One write for the whole tree, so a failure leaves none of it behind.
        let mut bytes = Vec::new();
        let mut spans = Vec::with_capacity(records.len());
        for record in &records {
            let start = bytes.len();
            serde_json::to_writer(&mut bytes, &record.turns)?;
            spans.push((start, bytes.len() - start));
        }
        let file = match &mut self.file {
            Some(file) => file,
            None => self.file.insert(tempfile::tempfile()?),
        };
        file.seek(SeekFrom::Start(self.end))?;
        file.write_all(&bytes)?;
        for (record, (start, len)) in records.into_iter().zip(spans) {
            self.by_thread
                .insert(record.thread_id.clone(), self.entries.len());
            self.entries.push(Entry {
                outline: outlined(record),
                offset: self.end + start as u64,
                len,
            });
        }
        self.end += bytes.len() as u64;
        Ok(())
    }

    /// An archived subagent's record with all its turns, read from the file.
    /// Only that subagent's bytes are read.
    ///
    /// When they cannot be read, the record carries what the agent view lists.
    pub(super) fn load(&self, thread_id: &str) -> Option<SubagentRecord> {
        let entry = self.entries.get(*self.by_thread.get(thread_id)?)?;
        let outline = &entry.outline;
        let turns = self.read_turns(entry).unwrap_or_else(|error| {
            tracing::warn!("could not read back a finished subagent's turns: {error}");
            outline.turns.clone()
        });
        Some(SubagentRecord {
            thread_id: outline.thread_id.clone(),
            parent_thread_id: outline.parent_thread_id.clone(),
            path: outline.path.clone(),
            name: outline.name.clone(),
            kind: outline.kind.clone(),
            model: outline.model.clone(),
            turns,
        })
    }

    /// Every archived subagent as the agent view lists it, parents before
    /// children. This reads nothing from the file.
    pub(super) fn outlines(&self) -> impl Iterator<Item = &SubagentRecord> {
        self.entries.iter().map(|entry| &entry.outline)
    }

    fn read_turns(&self, entry: &Entry) -> io::Result<Vec<Turn>> {
        let mut file = self
            .file
            .as_ref()
            .ok_or_else(|| io::Error::other("the subagent archive has no file"))?;
        let mut bytes = vec![0; entry.len];
        file.seek(SeekFrom::Start(entry.offset))?;
        file.read_exact(&mut bytes)?;
        Ok(serde_json::from_slice(&bytes)?)
    }
}

/// What the agent view lists of a subagent: its turns without their work,
/// which leaves when each ran, how it ended, and what it told other agents.
fn outlined(mut record: SubagentRecord) -> SubagentRecord {
    for turn in &mut record.turns {
        turn.items.retain(|item| {
            matches!(
                item.payload,
                ThreadItemPayload::CollabAgentToolCall { .. }
                    | ThreadItemPayload::SubAgentActivity { .. }
            )
        });
        turn.items.shrink_to_fit();
        turn.items_view = TurnItemsView::Summary;
    }
    record
}

#[cfg(test)]
#[path = "subagent_archive_tests.rs"]
mod tests;
