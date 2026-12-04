//! Builds a transcript's turns as Claude Code appends to it, so a transcript
//! that grew is not read again from its start.

use super::Content;
use super::History;
use super::HistoryBuilder;
use super::Tail;
use super::Transcript;
use super::chain::Links;
use super::chain::Side;
use codex_utils_absolute_path::AbsolutePathBuf;
use serde_json::Value;

/// Roughly what a reader keeps for each record UUID it has seen, in bytes.
const LINK_WEIGHT: usize = 160;

/// Roughly what a turn item takes besides its text, in bytes.
const ITEM_WEIGHT: usize = 512;

/// The turns of the records read so far, and what is needed to go on from
/// them when the transcript grows.
#[derive(Debug, Clone)]
pub(crate) struct HistoryReader {
    links: Links,
    /// Whether each record that turns are built from belonged to the
    /// conversation when it was read, by its row in `links`.
    shown: Vec<(usize, bool)>,
    builder: HistoryBuilder,
    /// Roughly how many bytes the turns take.
    content: usize,
}

impl HistoryReader {
    pub(crate) fn new(transcript: Transcript, cwd: AbsolutePathBuf) -> Self {
        let (side, agents) = match transcript {
            Transcript::Session(agents) => (Side::Session, Some(agents)),
            Transcript::Subagent => (Side::Subagent, None),
        };
        Self {
            links: Links::new(side),
            shown: Vec::new(),
            builder: HistoryBuilder::new(cwd, agents),
            content: 0,
        }
    }

    /// Reads a whole transcript's records, in order.
    pub(crate) fn read(transcript: Transcript, cwd: AbsolutePathBuf, records: &[Value]) -> Self {
        let mut reader = Self::new(transcript, cwd);
        // A new reader has no earlier turns for these records to change.
        reader.take(records);
        reader
    }

    /// Takes the records appended to the transcript since the last call, in
    /// order.
    ///
    /// Returns `None` when they change which earlier records belong to the
    /// conversation, as after the user rewinds. The turns built so far no
    /// longer stand then, and the whole transcript must be read into a new
    /// reader.
    pub(crate) fn extend(mut self, records: &[Value]) -> Option<Self> {
        self.take(records).then_some(self)
    }

    /// The turns of the records read so far.
    pub(crate) fn history(&self, tail: Tail<'_>) -> History {
        self.builder.history(tail)
    }

    /// Roughly how many bytes the reader takes in memory. Records that are
    /// not part of the conversation's turns count for their links alone, so a
    /// large transcript with little to show weighs little.
    pub(crate) fn weight(&self) -> usize {
        self.content + self.links.uuids() * LINK_WEIGHT
    }

    /// Reads `records` and reports whether the turns built before still stand.
    fn take(&mut self, records: &[Value]) -> bool {
        let rows: Vec<Option<usize>> = records
            .iter()
            .map(|record| self.links.push(record))
            .collect();
        let kept = self.links.kept();
        if self.shown.iter().any(|(row, shown)| kept[*row] != *shown) {
            return false;
        }
        for (record, row) in records.iter().zip(rows) {
            let Some(content) = Content::of(record) else {
                continue;
            };
            let keep = row.is_none_or(|row| kept[row]);
            if let Some(row) = row {
                self.shown.push((row, keep));
            }
            if keep && self.builder.record(content, record) {
                self.content += ITEM_WEIGHT + text_size(record);
            }
        }
        true
    }
}

/// How many bytes of text a record holds.
fn text_size(value: &Value) -> usize {
    match value {
        Value::String(text) => text.len(),
        Value::Array(items) => items.iter().map(text_size).sum(),
        Value::Object(fields) => fields.values().map(text_size).sum(),
        Value::Null | Value::Bool(_) | Value::Number(_) => 0,
    }
}
