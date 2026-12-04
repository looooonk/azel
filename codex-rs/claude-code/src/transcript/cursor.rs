//! Follows a transcript as Claude Code appends to it, for readers that keep
//! what they built from it.
//!
//! A transcript that did not change is not opened, and one that grew is read
//! from where the last read ended. Claude Code also rewrites transcripts: it
//! cuts a retracted record out of the last 64 KiB in place, and a session
//! file can be replaced outright. A cursor notices both and starts over.

use super::read_lines;
use serde::Deserialize;
use serde::Deserializer;
use serde::de::IgnoredAny;
use serde::de::MapAccess;
use serde::de::Visitor;
use serde_json::Map;
use serde_json::Value;
use std::fmt;
use std::fs;
use std::hash::DefaultHasher;
use std::hash::Hash;
use std::hash::Hasher;
use std::io;
use std::io::Read;
use std::io::Seek;
use std::path::Path;
use std::time::SystemTime;

/// How far back Claude Code edits a transcript in place.
const REWRITABLE_TAIL: u64 = 64 * 1024;

/// The fields that link records together and say what kind they are. Records
/// that carry no conversation content are reduced to these.
const LINK_FIELDS: &[&str] = &[
    "type",
    "subtype",
    "uuid",
    "parentUuid",
    "logicalParentUuid",
    "isSidechain",
    "timestamp",
    "leafUuid",
    "explicit",
];

/// A position in a transcript that moves forward as the transcript grows.
#[derive(Debug, Clone, Default)]
pub struct TranscriptCursor {
    /// The file as of the last read.
    stamp: Option<Stamp>,
    /// Where the next read starts: the end of the last complete record.
    offset: u64,
    /// A fingerprint of the bytes before `offset` that Claude Code may still
    /// rewrite. An append leaves them alone.
    tail: u64,
}

/// What [`TranscriptCursor::read`] found.
#[derive(Debug, Clone, PartialEq)]
pub struct TranscriptRead {
    pub growth: Growth,
    /// The records read, in file order. `user` and `assistant` records are
    /// whole. Every other record keeps only the fields that link records
    /// together and its attachment type, since its content is not part of the
    /// conversation and can be large.
    pub records: Vec<Value>,
}

/// How a transcript changed since a cursor last read it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Growth {
    /// Nothing changed, so nothing was read.
    Unchanged,
    /// The records are the ones appended since the last read.
    Appended,
    /// The records are the whole transcript: this is the first read, or the
    /// file was replaced or rewritten, and what was read before no longer
    /// stands.
    Whole,
}

/// What identifies the contents a cursor has read.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Stamp {
    len: u64,
    modified: SystemTime,
    #[cfg(unix)]
    identity: (u64, u64),
}

impl Stamp {
    fn of(metadata: &fs::Metadata) -> io::Result<Self> {
        Ok(Self {
            len: metadata.len(),
            modified: metadata.modified()?,
            #[cfg(unix)]
            identity: {
                use std::os::unix::fs::MetadataExt;
                (metadata.dev(), metadata.ino())
            },
        })
    }

    /// Whether `later` can be this file with more appended to it.
    fn grew_into(&self, later: &Self) -> bool {
        #[cfg(unix)]
        if self.identity != later.identity {
            return false;
        }
        later.len > self.len
    }
}

impl TranscriptCursor {
    /// Reads what changed in the transcript since the last read.
    ///
    /// # Errors
    ///
    /// Fails when the transcript cannot be opened or read. The cursor then
    /// stays where it was.
    pub fn read(&mut self, path: &Path) -> io::Result<TranscriptRead> {
        let listed = Stamp::of(&fs::metadata(path)?)?;
        if self.stamp.as_ref() == Some(&listed) {
            return Ok(TranscriptRead {
                growth: Growth::Unchanged,
                records: Vec::new(),
            });
        }
        let mut file = fs::File::open(path)?;
        // The path may name another file by now.
        let stamp = Stamp::of(&file.metadata()?)?;
        let appended = match &self.stamp {
            Some(read) if read.grew_into(&stamp) => {
                fingerprint(&mut file, self.offset)? == Some(self.tail)
            }
            _ => false,
        };
        let offset = if appended { self.offset } else { 0 };
        file.seek(io::SeekFrom::Start(offset))?;
        let mut records = Vec::new();
        let read = read_lines(io::BufReader::new(&file), |line| {
            let Some(record) = conversation_record(line) else {
                return false;
            };
            records.extend(record);
            true
        })?;
        let end = offset + read;
        let tail = fingerprint(&mut file, end)?.unwrap_or_default();
        *self = Self {
            stamp: Some(stamp),
            offset: end,
            tail,
        };
        Ok(TranscriptRead {
            growth: if appended {
                Growth::Appended
            } else {
                Growth::Whole
            },
            records,
        })
    }
}

/// Fingerprints the bytes Claude Code may rewrite before `end`, or returns
/// `None` when the file no longer reaches `end`.
fn fingerprint(file: &mut fs::File, end: u64) -> io::Result<Option<u64>> {
    let start = end.saturating_sub(REWRITABLE_TAIL);
    file.seek(io::SeekFrom::Start(start))?;
    let mut bytes = vec![0; usize::try_from(end - start).unwrap_or(usize::MAX)];
    match file.read_exact(&mut bytes) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(error) => return Err(error),
    }
    let mut hasher = DefaultHasher::new();
    bytes.hash(&mut hasher);
    Ok(Some(hasher.finish()))
}

/// Decodes one line. Returns `None` for a line that is not complete JSON, and
/// `Some(None)` for JSON that is not a record.
fn conversation_record(line: &str) -> Option<Option<Value>> {
    match serde_json::from_str::<ConversationRecord>(line) {
        Ok(record) => Some(Some(Value::Object(record.0))),
        // Valid JSON that is not an object is a line to skip, not to wait for.
        Err(_) => serde_json::from_str::<IgnoredAny>(line).ok().map(|_| None),
    }
}

/// Retains all fields of a conversation message, and only the links of an
/// auxiliary record. A message's tool output can be large, so decode it once.
struct ConversationRecord(Map<String, Value>);

impl<'de> Deserialize<'de> for ConversationRecord {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct RecordVisitor;

        impl<'de> Visitor<'de> for RecordVisitor {
            type Value = ConversationRecord;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("a transcript record")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut fields: A) -> Result<Self::Value, A::Error> {
                let mut record = Map::new();
                let mut whole = None;
                let mut deferred = Vec::new();
                while let Some(key) = fields.next_key::<String>()? {
                    if key == "type" {
                        let kind = fields.next_value::<Value>()?;
                        whole = Some(matches!(kind.as_str(), Some("user" | "assistant")));
                        record.insert(key, kind);
                    } else if whole == Some(true) || LINK_FIELDS.contains(&key.as_str()) {
                        record.insert(key, fields.next_value()?);
                    } else if whole.is_none() || key == "attachment" {
                        // For fields before the type, borrow from the line until we
                        // know what to keep. Other metadata payloads can be skipped.
                        deferred.push((key, fields.next_value::<&serde_json::value::RawValue>()?));
                    } else {
                        fields.next_value::<IgnoredAny>()?;
                    }
                }
                for (key, raw) in deferred {
                    if whole == Some(true) {
                        let value =
                            serde_json::from_str(raw.get()).map_err(serde::de::Error::custom)?;
                        record.insert(key, value);
                    } else if key == "attachment" {
                        let kind = serde_json::from_str::<AttachmentType>(raw.get())
                            .ok()
                            .and_then(|attachment| attachment.kind);
                        let fields = kind.map(|kind| ("type".to_owned(), kind));
                        record.insert(key, Value::Object(fields.into_iter().collect()));
                    }
                }
                Ok(ConversationRecord(record))
            }
        }
        deserializer.deserialize_map(RecordVisitor)
    }
}

/// The `type` of an attachment, whatever else the attachment holds.
#[derive(Deserialize)]
struct AttachmentType {
    #[serde(rename = "type", default)]
    kind: Option<Value>,
}

#[cfg(test)]
#[path = "cursor_tests.rs"]
mod tests;
