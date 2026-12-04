//! Keeps the turns built from stored transcripts, so that reading a
//! conversation again costs only what changed in it.
//!
//! The Agents view reads a session and every subagent it started every few
//! seconds, and building the turns of a large transcript takes close to a
//! second. A transcript that did not change is not opened here at all, and
//! one that grew is read from where the last read ended.
//!
//! What was built from a transcript stands while the file is the same one and
//! was only appended to, and while it is read for the same view: the same
//! working directory and the same subagent threads. The user rewinding the
//! conversation, or Claude Code rewriting the file, builds it again.
//!
//! The transcripts read longest ago are dropped once everything kept
//! outgrows a budget. The transcript just read always stays.

use crate::history::AgentThreads;
use crate::history::History;
use crate::history::HistoryReader;
use crate::history::Tail;
use crate::history::Transcript;
use crate::live::lock;
use crate::threads;
use azel_claude_code::Growth;
use azel_claude_code::SessionScan;
use azel_claude_code::TranscriptCursor;
use azel_claude_code::TranscriptRead;
use codex_app_server_protocol::Thread;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::collections::HashMap;
use std::io;
use std::path::Path;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::Mutex;

/// How much is kept across transcripts, in bytes of
/// [`HistoryReader::weight`]. It holds a long conversation and its subagents
/// several times over.
const BUDGET: usize = 128 * 1024 * 1024;
/// Empty and metadata-only transcripts still own paths, summaries and map entries.
const MAX_TRANSCRIPTS: usize = 256;

/// The turns of the transcripts read lately.
pub(super) struct Histories {
    budget: usize,
    slots: Mutex<Slots>,
}

#[derive(Default)]
struct Slots {
    by_transcript: HashMap<PathBuf, Slot>,
    /// Counts reads, which orders the slots by when each was last read.
    reads: u64,
}

struct Slot {
    parsed: Arc<Mutex<Parsed>>,
    last_read: u64,
    weight: usize,
}

/// What a transcript held when it was last read.
#[derive(Default)]
struct Parsed {
    cursor: TranscriptCursor,
    /// A session's summary. A subagent's transcript has none.
    summary: Option<SessionScan>,
    /// The turns, and the view they were built for.
    turns: Option<(View, HistoryReader)>,
}

/// What decides a transcript's turns besides its records: whose transcript it
/// is, with the threads of its subagents, and the directory its paths are
/// shown from.
type View = (Transcript, AbsolutePathBuf);

impl Default for Histories {
    fn default() -> Self {
        Self::with_budget(BUDGET)
    }
}

impl Histories {
    fn with_budget(budget: usize) -> Self {
        Self {
            budget,
            slots: Mutex::default(),
        }
    }

    /// Reads a session: its thread as its transcript summarizes it, and its
    /// history. `running` names the turn the session is running, if any, and
    /// is asked once the transcript has been read.
    ///
    /// This blocks on file I/O.
    ///
    /// # Errors
    ///
    /// Fails when the transcript cannot be read.
    pub(super) fn session(
        &self,
        transcript: &Path,
        agents: AgentThreads,
        fallback_cwd: &AbsolutePathBuf,
        running: impl FnOnce() -> Option<String>,
    ) -> io::Result<(Thread, History)> {
        self.read(transcript, |parsed| {
            let read = parsed.cursor.read(transcript)?;
            if read.growth == Growth::Whole {
                // A rewritten transcript is summarized from its start too.
                parsed.summary = None;
            }
            let summary = parsed
                .summary
                .get_or_insert_with(|| SessionScan::new(transcript.to_path_buf()));
            if read.growth != Growth::Unchanged {
                summary.refresh()?;
            }
            let thread = threads::stored_thread(summary.session(), fallback_cwd);
            let cwd = AbsolutePathBuf::from_absolute_path_checked(thread.cwd.as_path())?;
            let reader = parsed.refresh(transcript, read, (Transcript::Session(agents), cwd))?;
            let running = running();
            let tail = running.as_deref().map_or(Tail::Settled, Tail::Running);
            Ok((thread, reader.history(tail)))
        })
    }

    /// Reads a subagent's history from its own transcript.
    ///
    /// This blocks on file I/O.
    ///
    /// # Errors
    ///
    /// Fails when the transcript cannot be read.
    pub(super) fn subagent(&self, transcript: &Path, cwd: &AbsolutePathBuf) -> io::Result<History> {
        self.read(transcript, |parsed| {
            let read = parsed.cursor.read(transcript)?;
            let reader = parsed.refresh(transcript, read, (Transcript::Subagent, cwd.clone()))?;
            Ok(reader.history(Tail::Settled))
        })
    }

    /// Runs `read` on what is kept for a transcript. Reads of one transcript
    /// take turns, and reads of different transcripts do not wait for each
    /// other.
    fn read<T>(
        &self,
        transcript: &Path,
        read: impl FnOnce(&mut Parsed) -> io::Result<T>,
    ) -> io::Result<T> {
        let parsed = {
            let mut slots = lock(&self.slots);
            slots.reads += 1;
            let last_read = slots.reads;
            let slot = slots
                .by_transcript
                .entry(transcript.to_path_buf())
                .or_insert_with(|| Slot {
                    parsed: Arc::default(),
                    last_read,
                    weight: 0,
                });
            slot.last_read = last_read;
            slot.parsed.clone()
        };
        // Publish the weight or remove a failed read before another reader of
        // this same slot can commit a newer result.
        let mut state = lock(&parsed);
        let result = read(&mut state);
        if result.is_err() {
            // A read that failed part of the way may have left the turns
            // behind the cursor.
            *state = Parsed::default();
        }
        let weight = state
            .turns
            .as_ref()
            .map_or(0, |(_, reader)| reader.weight());
        let mut slots = lock(&self.slots);
        // Another read may have dropped the slot, or started a new one.
        let Some(slot) = slots
            .by_transcript
            .get_mut(transcript)
            .filter(|slot| Arc::ptr_eq(&slot.parsed, &parsed))
        else {
            return result;
        };
        if result.is_ok() {
            slot.weight = weight;
            slots.evict(self.budget, transcript);
        } else {
            // Nothing is kept for a transcript that cannot be read, such as
            // one that was deleted.
            slots.by_transcript.remove(transcript);
        }
        result
    }
}

impl Slots {
    /// Drops the slots read longest ago until the rest fit `budget`, but
    /// never the slot of the transcript just read.
    fn evict(&mut self, budget: usize, read: &Path) {
        let mut weight: usize = self.by_transcript.values().map(|slot| slot.weight).sum();
        while weight > budget || self.by_transcript.len() > MAX_TRANSCRIPTS {
            let oldest = self
                .by_transcript
                .iter()
                .filter(|(transcript, _)| transcript.as_path() != read)
                .min_by_key(|(_, slot)| slot.last_read)
                .map(|(transcript, slot)| (transcript.clone(), slot.weight));
            let Some((transcript, freed)) = oldest else {
                return;
            };
            self.by_transcript.remove(&transcript);
            weight -= freed;
        }
    }
}

impl Parsed {
    /// Brings the turns up to date with what `read` found in the transcript.
    fn refresh(
        &mut self,
        transcript: &Path,
        read: TranscriptRead,
        view: View,
    ) -> io::Result<&HistoryReader> {
        let built = self
            .turns
            .take()
            .filter(|(built_for, _)| *built_for == view);
        let current = match (built, read.growth) {
            (Some((_, reader)), Growth::Unchanged) => Some(reader),
            // The user rewinding leaves no reader: earlier turns changed.
            (Some((_, reader)), Growth::Appended) => reader.extend(&read.records),
            (Some(_), Growth::Whole) | (None, _) => None,
        };
        let reader = match current {
            Some(reader) => reader,
            None => {
                let records = match read.growth {
                    Growth::Whole => read.records,
                    Growth::Unchanged | Growth::Appended => {
                        self.cursor = TranscriptCursor::default();
                        self.cursor.read(transcript)?.records
                    }
                };
                HistoryReader::read(view.0.clone(), view.1.clone(), &records)
            }
        };
        Ok(&self.turns.insert((view, reader)).1)
    }
}

#[cfg(test)]
#[path = "histories_tests.rs"]
mod tests;
