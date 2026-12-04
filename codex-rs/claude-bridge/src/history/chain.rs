//! Finds the records of a transcript that belong to the conversation the user
//! ended up with.
//!
//! Claude Code never removes what the user rewound past or retried. Each
//! record names its parent in `parentUuid`, and the conversation is the path
//! from the newest record back to the first, so replies on other branches stay
//! in the file as abandoned siblings. Reading the file in order would show
//! both branches as one conversation.
//!
//! The rules here follow what Claude Code 2.1.334 does when it resumes a
//! session, and only what its transcripts record:
//!
//! - Records linked through `parentUuid` form a tree. A compaction boundary
//!   starts with no parent and names the record it continues in
//!   `logicalParentUuid`, which joins it to the same tree. Old `progress`
//!   records are skipped, and their children hang from their parent.
//! - The conversation is the path from the tree's last record to its root.
//! - A `last-prompt` record marked `explicit` is where the user rewound to.
//!   What followed that record before the rewind is left behind, along with
//!   anything recorded under it later, so the conversation ends there until
//!   new records continue from it. An explicit one without a leaf means the
//!   user rewound to an empty conversation.
//! - One reply with several tool calls is stored as several assistant records
//!   that share a message ID, each tool result hanging from its own call.
//!   Those siblings and their results belong to the path too.
//!
//! Anything the links cannot decide is kept: records without a UUID, records
//! in a tree of their own such as a transcript whose records carry no parent
//! links at all, and records whose parent is not in the file.

use serde_json::Value;
use std::collections::HashMap;

/// Which records of a transcript take part in its conversation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Side {
    /// A session's own records. Its sidechain records belong to subagents.
    Session,
    /// A subagent's transcript, whose records are all sidechain records.
    Subagent,
}

/// An index into [`Links::rows`].
type RowId = u32;

/// A record UUID, numbered in the order the UUIDs were first seen.
type Key = u32;

/// What a UUID names, once a record with it has been read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Named {
    /// Only another record's parent link so far.
    Nothing,
    /// The latest row with this UUID.
    Row(RowId),
    /// An old `progress` record, with the parent its children continue from.
    Skipped(Option<Key>),
}

#[derive(Debug, Clone)]
struct Row {
    parent: Option<Key>,
    /// The record a compaction boundary continues, which has no parent.
    logical_parent: Option<Key>,
    /// The API message an assistant record is part of.
    message: Option<u32>,
    is_tool_result: bool,
    /// File snapshots and fork briefings are not where a conversation ends.
    ends_conversation: bool,
}

/// A point the user rewound the conversation to.
#[derive(Debug, Clone, Copy)]
struct Rewind {
    leaf: Key,
    /// How many rows had been read when the user rewound.
    since: RowId,
}

/// The parent links of the records read so far, without their content.
#[derive(Debug, Clone)]
pub(crate) struct Links {
    side: Side,
    keys: HashMap<Box<str>, Key>,
    named: Vec<Named>,
    messages: HashMap<Box<str>, u32>,
    rows: Vec<Row>,
    /// The latest rewind, until a checkpoint or a compaction ends it.
    rewind: Option<Rewind>,
    /// Rows before this one were left behind by a rewind to an empty
    /// conversation.
    cleared_before: RowId,
    /// Whether nothing has been recorded since that rewind.
    cleared: bool,
}

impl Links {
    pub(crate) fn new(side: Side) -> Self {
        Self {
            side,
            keys: HashMap::new(),
            named: Vec::new(),
            messages: HashMap::new(),
            rows: Vec::new(),
            rewind: None,
            cleared_before: 0,
            cleared: false,
        }
    }

    /// Notes one record, in file order. Returns its row when the record takes
    /// part in the conversation's links, so the caller can ask [`Links::kept`]
    /// about it later.
    pub(crate) fn push(&mut self, record: &Value) -> Option<usize> {
        let field = |key: &str| record.get(key).and_then(Value::as_str);
        let kind = field("type")?;
        if kind == "last-prompt" {
            self.checkpoint(record);
            return None;
        }
        let uuid = field("uuid")?;
        let parent = field("parentUuid").filter(|parent| !parent.is_empty());
        if kind == "progress" {
            let parent = parent.map(|parent| self.intern(parent));
            let uuid = self.intern(uuid);
            self.named[uuid as usize] = Named::Skipped(parent);
            return None;
        }
        if !matches!(kind, "user" | "assistant" | "attachment" | "system") {
            return None;
        }
        let sidechain = record.get("isSidechain").and_then(Value::as_bool) == Some(true);
        if self.side == Side::Session && sidechain {
            return None;
        }
        let subtype = field("subtype");
        let message = record.get("message");
        let attachment = record
            .get("attachment")
            .and_then(|attachment| attachment.get("type"))
            .and_then(Value::as_str);
        let row = Row {
            parent: parent.map(|parent| self.intern(parent)),
            logical_parent: field("logicalParentUuid").map(|parent| self.intern(parent)),
            message: (kind == "assistant")
                .then(|| message?.get("id")?.as_str())
                .flatten()
                .map(|id| self.intern_message(id)),
            is_tool_result: kind == "user" && has_tool_result(message),
            ends_conversation: !matches!(
                (kind, subtype, attachment),
                ("system", Some("file_snapshot"), _) | ("attachment", _, Some("fork_briefing"))
            ),
        };
        let id = RowId::try_from(self.rows.len()).ok()?;
        let uuid = self.intern(uuid);
        self.named[uuid as usize] = Named::Row(id);
        self.rows.push(row);
        self.cleared = false;
        if kind == "system" && subtype == Some("compact_boundary") {
            // Claude Code forgets a checkpoint once the conversation is compacted.
            self.rewind = None;
        }
        Some(id as usize)
    }

    /// How many record UUIDs the links know, which is what their size in
    /// memory grows with.
    pub(crate) fn uuids(&self) -> usize {
        self.named.len()
    }

    /// Which rows belong to the conversation, by the row numbers
    /// [`Links::push`] returned.
    pub(crate) fn kept(&self) -> Vec<bool> {
        let count = self.rows.len();
        if self.cleared {
            return vec![false; count];
        }
        let parents = self.parents();
        let roots = roots(&parents);
        let rewind = self.rewind.and_then(|rewind| {
            let target = self.row_named(rewind.leaf)?;
            let abandoned = abandoned(&parents, target, rewind.since);
            Some((target, rewind.since, abandoned))
        });
        // Where the conversation of each tree ends, by the tree's root: at
        // its last record, or where the user rewound to.
        let mut ends: HashMap<RowId, RowId> = HashMap::new();
        if let Some((target, _, _)) = &rewind {
            ends.insert(roots[*target as usize], *target);
        }
        for (row, links) in self.rows.iter().enumerate() {
            let id = row as RowId;
            let continues = match &rewind {
                Some((target, since, abandoned)) if roots[row] == roots[*target as usize] => {
                    id >= *since && !abandoned[row]
                }
                _ => true,
            };
            let end = ends.entry(roots[row]).or_insert(id);
            if links.ends_conversation && continues {
                *end = id;
            }
        }
        let mut kept = vec![false; count];
        for end in ends.into_values() {
            if end < self.cleared_before {
                continue;
            }
            for row in std::iter::successors(Some(end), |row| parents[*row as usize]) {
                kept[row as usize] = true;
            }
        }
        self.keep_parallel_calls(&parents, &mut kept);
        kept
    }

    /// Each row's parent row. The links of a loop are left out, because none
    /// of them can be trusted, so every walk towards a root ends.
    fn parents(&self) -> Vec<Option<RowId>> {
        let mut parents: Vec<Option<RowId>> = self
            .rows
            .iter()
            .enumerate()
            .map(|(row, links)| {
                let named = |uuid: Option<Key>| {
                    self.row_named(uuid?)
                        .filter(|parent| *parent as usize != row)
                };
                named(links.parent).or_else(|| named(links.logical_parent))
            })
            .collect();
        // 0: not walked, 1: on the current walk, 2: known to reach a root.
        let mut state = vec![0u8; parents.len()];
        let mut path = Vec::new();
        for start in 0..parents.len() {
            let mut row = start;
            while state[row] == 0 {
                state[row] = 1;
                path.push(row);
                match parents[row] {
                    Some(parent) if state[parent as usize] == 1 => {
                        let looped = path
                            .iter()
                            .rposition(|on_path| *on_path == parent as usize)
                            .unwrap_or(0);
                        for row in &path[looped..] {
                            parents[*row] = None;
                        }
                    }
                    Some(parent) => row = parent as usize,
                    None => {}
                }
            }
            for row in path.drain(..) {
                state[row] = 2;
            }
        }
        parents
    }

    /// Keeps every part of a reply that is on the path, and the results of
    /// its tool calls. Parallel calls are stored as sibling records, so the
    /// path from the last record runs through only one of them.
    fn keep_parallel_calls(&self, parents: &[Option<RowId>], kept: &mut [bool]) {
        let mut on_path = vec![false; self.messages.len()];
        for (row, links) in self.rows.iter().enumerate() {
            if let (true, Some(message)) = (kept[row], links.message) {
                on_path[message as usize] = true;
            }
        }
        let in_reply = |row: usize| {
            self.rows[row]
                .message
                .is_some_and(|message| on_path[message as usize])
        };
        for (row, links) in self.rows.iter().enumerate() {
            kept[row] |= in_reply(row)
                || links.is_tool_result && parents[row].is_some_and(|call| in_reply(call as usize));
        }
    }

    fn checkpoint(&mut self, record: &Value) {
        let explicit = record.get("explicit").and_then(Value::as_bool) == Some(true);
        let since = RowId::try_from(self.rows.len()).unwrap_or(RowId::MAX);
        match record.get("leafUuid") {
            Some(Value::String(leaf)) if !leaf.is_empty() => {
                let leaf = self.intern(leaf);
                self.rewind = match self.rewind {
                    _ if explicit => Some(Rewind { leaf, since }),
                    // Claude Code repeats a checkpoint without marking it again.
                    Some(rewind) if rewind.leaf == leaf => Some(rewind),
                    _ => None,
                };
                // A checkpoint inside a conversation that was left empty
                // brings that conversation back.
                if self
                    .row_named(leaf)
                    .is_some_and(|row| row < self.cleared_before)
                {
                    self.cleared_before = 0;
                }
                self.cleared = false;
            }
            Some(Value::Null) if explicit => {
                self.rewind = None;
                self.cleared_before = since;
                self.cleared = true;
            }
            _ => {}
        }
    }

    /// The row a UUID names, looking past skipped records to their parents.
    fn row_named(&self, uuid: Key) -> Option<RowId> {
        let mut uuid = uuid;
        // A chain of skipped records cannot be longer than the names read.
        for _ in 0..=self.named.len() {
            match self.named[uuid as usize] {
                Named::Row(row) => return Some(row),
                Named::Skipped(parent) => uuid = parent?,
                Named::Nothing => return None,
            }
        }
        None
    }

    fn intern(&mut self, uuid: &str) -> Key {
        if let Some(key) = self.keys.get(uuid) {
            return *key;
        }
        let key = Key::try_from(self.named.len()).unwrap_or(Key::MAX);
        self.keys.insert(uuid.into(), key);
        self.named.push(Named::Nothing);
        key
    }

    fn intern_message(&mut self, id: &str) -> u32 {
        let next = u32::try_from(self.messages.len()).unwrap_or(u32::MAX);
        *self.messages.entry(id.into()).or_insert(next)
    }
}

/// The root of each row's tree.
fn roots(parents: &[Option<RowId>]) -> Vec<RowId> {
    let mut roots = vec![RowId::MAX; parents.len()];
    let mut path = Vec::new();
    for start in 0..parents.len() {
        let mut row = start;
        while roots[row] == RowId::MAX {
            path.push(row);
            match parents[row] {
                Some(parent) => row = parent as usize,
                None => break,
            }
        }
        let root = match roots[row] {
            RowId::MAX => row as RowId,
            root => root,
        };
        for row in path.drain(..) {
            roots[row] = root;
        }
    }
    roots
}

/// The rows a rewind to `target` left behind: what followed `target` before
/// the rewind, which is every row under it read before `since`, and whatever
/// was recorded under those rows afterwards.
fn abandoned(parents: &[Option<RowId>], target: RowId, since: RowId) -> Vec<bool> {
    #[derive(Clone, Copy, PartialEq)]
    enum Place {
        Unknown,
        /// Not under the rewind target.
        Elsewhere,
        Continues,
        Abandoned,
    }
    let mut places = vec![Place::Unknown; parents.len()];
    places[target as usize] = Place::Continues;
    let mut path = Vec::new();
    for start in 0..parents.len() {
        let mut row = start;
        while places[row] == Place::Unknown {
            path.push(row);
            match parents[row] {
                Some(parent) => row = parent as usize,
                None => break,
            }
        }
        let mut above = match places[row] {
            Place::Unknown => Place::Elsewhere,
            known => known,
        };
        while let Some(row) = path.pop() {
            above = match above {
                Place::Elsewhere | Place::Abandoned => above,
                Place::Unknown | Place::Continues if (row as RowId) < since => Place::Abandoned,
                Place::Unknown | Place::Continues => Place::Continues,
            };
            places[row] = above;
        }
    }
    places
        .into_iter()
        .map(|place| place == Place::Abandoned)
        .collect()
}

fn has_tool_result(message: Option<&Value>) -> bool {
    message
        .and_then(|message| message.get("content"))
        .and_then(Value::as_array)
        .is_some_and(|blocks| {
            blocks
                .iter()
                .any(|block| block.get("type").and_then(Value::as_str) == Some("tool_result"))
        })
}

#[cfg(test)]
#[path = "chain_tests.rs"]
mod tests;
