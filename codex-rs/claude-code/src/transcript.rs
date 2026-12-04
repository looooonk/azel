//! Reads Claude Code transcript files, which hold one JSON record per line.
//!
//! Transcripts are an internal Claude Code format that a running session keeps
//! appending to, so reading is lenient: a line that is not a JSON object is
//! skipped, invalid UTF-8 is replaced instead of failing the file, and a final
//! line that is still being written is left for the next read.

use serde::Deserialize;
use serde::Deserializer;
use serde::de::IgnoredAny;
use serde::de::MapAccess;
use serde::de::SeqAccess;
use serde::de::Visitor;
use serde_json::Value;
use std::borrow::Cow;
use std::fmt;
use std::fs;
use std::io;
use std::io::BufRead;
use std::io::Seek;
use std::path::Path;

mod cursor;

pub use cursor::Growth;
pub use cursor::TranscriptCursor;
pub use cursor::TranscriptRead;

/// Longest first prompt kept as a fallback session title, in characters.
const PROMPT_TITLE_CHARS: usize = 200;

/// Recognized Claude Code wrappers. Custom HTML elements also contain hyphens.
const GENERATED_TAGS: &[&str] = &[
    "bash-input",
    "bash-stderr",
    "bash-stdout",
    "channel",
    "command-args",
    "command-message",
    "command-name",
    "cross-session-message",
    "fork-boilerplate",
    "ide_opened_file",
    "ide_selection",
    "local-command-caveat",
    "local-command-stderr",
    "local-command-stdout",
    "new-diagnostics",
    "system-reminder",
    "task-notification",
    "teammate-message",
    "tick",
    "ultraplan",
    "user-memory-input",
    "user-prompt-submit-hook",
];

/// Reads every well-formed record of a transcript, in order.
///
/// # Errors
///
/// Fails when the transcript cannot be opened or read.
pub fn read_transcript(path: &Path) -> io::Result<Vec<Value>> {
    let mut records = Vec::new();
    read_transcript_from(path, /*offset*/ 0, |record| records.push(record))?;
    Ok(records)
}

/// Reads the well-formed records that start at or after byte `offset`, in
/// order, and returns the offset to continue from once the transcript grows.
///
/// # Errors
///
/// Fails when the transcript cannot be opened or read.
pub fn read_transcript_from(
    path: &Path,
    offset: u64,
    mut on_record: impl FnMut(Value),
) -> io::Result<u64> {
    let mut file = fs::File::open(path)?;
    file.seek(io::SeekFrom::Start(offset))?;
    let read = read_lines(
        io::BufReader::new(file),
        |line| match serde_json::from_str::<Value>(line) {
            Ok(record @ Value::Object(_)) => {
                on_record(record);
                true
            }
            Ok(_) => true,
            Err(_) => false,
        },
    )?;
    Ok(offset + read)
}

/// Calls `on_line` with each line and returns how many bytes were consumed.
///
/// `on_line` reports whether the line was a complete record. A final line
/// without a newline is consumed only when it was, because a running session
/// may be partway through writing it.
pub(crate) fn read_lines(
    mut reader: impl BufRead,
    mut on_line: impl FnMut(&str) -> bool,
) -> io::Result<u64> {
    let mut consumed = 0;
    let mut line = Vec::new();
    loop {
        line.clear();
        let read = reader.read_until(b'\n', &mut line)?;
        if read == 0 {
            return Ok(consumed);
        }
        let complete = on_line(&String::from_utf8_lossy(&line));
        if !complete && line.last() != Some(&b'\n') {
            return Ok(consumed);
        }
        consumed += u64::try_from(read).unwrap_or(u64::MAX);
    }
}

/// Whether user-role text was written by Claude Code rather than typed: it
/// starts with one of the tags Claude Code wraps around slash commands, shell
/// and local command output, IDE context, reminders, and notifications.
///
/// Other text that starts with `<`, such as pasted markup, is a prompt. A
/// message can hold several text blocks, so check each block on its own: a
/// typed prompt often follows a generated block.
pub fn is_generated_prompt(text: &str) -> bool {
    let Some(rest) = text.trim_start().strip_prefix('<') else {
        return false;
    };
    let name_end = rest
        .find(|ch: char| !(ch.is_ascii_alphanumeric() || ch == '-' || ch == '_'))
        .unwrap_or(rest.len());
    let (name, after) = rest.split_at(name_end);
    if !name.starts_with(|ch: char| ch.is_ascii_lowercase())
        || !after.starts_with(|ch: char| ch == '>' || ch.is_whitespace())
    {
        return false;
    }
    GENERATED_TAGS.contains(&name)
}

/// Whether user-role text is the marker Claude Code records when the user
/// stops a turn, such as `[Request interrupted by user for tool use]`.
pub fn is_interrupt_marker(text: &str) -> bool {
    matches!(
        text.trim(),
        "[Request interrupted by user]" | "[Request interrupted by user for tool use]"
    )
}

/// The fields of a transcript record that a session summary needs. Everything
/// else, including tool output and images, is skipped without being built.
#[derive(Deserialize)]
pub(crate) struct Record<'a> {
    #[serde(rename = "type", borrow, default)]
    pub(crate) kind: Cow<'a, str>,
    #[serde(borrow, default)]
    pub(crate) timestamp: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    pub(crate) cwd: Option<Cow<'a, str>>,
    #[serde(rename = "gitBranch", borrow, default)]
    pub(crate) git_branch: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    pub(crate) entrypoint: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    pub(crate) version: Option<Cow<'a, str>>,
    #[serde(rename = "isMeta", default)]
    pub(crate) is_meta: bool,
    #[serde(rename = "isCompactSummary", default)]
    is_compact_summary: bool,
    #[serde(rename = "isSidechain", default)]
    pub(crate) is_sidechain: bool,
    #[serde(rename = "customTitle", default)]
    pub(crate) custom_title: Option<String>,
    #[serde(rename = "aiTitle", default)]
    pub(crate) ai_title: Option<String>,
    #[serde(borrow, default)]
    message: Option<&'a serde_json::value::RawValue>,
}

impl Record<'_> {
    /// The first line of a prompt the user typed, skipping tool results and
    /// the text Claude Code generates itself.
    pub(crate) fn typed_prompt(&self) -> Option<String> {
        // Other record kinds need only their metadata, even if Claude changes
        // the shape of the message or includes a large tool result.
        if self.is_compact_summary {
            return None;
        }
        let message: Message = serde_json::from_str(self.message?.get()).ok()?;
        let text = message.content.0?;
        let line = text.lines().map(str::trim).find(|line| !line.is_empty())?;
        Some(line.chars().take(PROMPT_TITLE_CHARS).collect())
    }
}

#[derive(Deserialize)]
struct Message {
    #[serde(default)]
    content: TypedText,
}

/// The text of a message that Claude Code did not generate: the string
/// itself, or the first such text block. Blocks are judged one by one because
/// a typed prompt can follow generated ones, such as the file an IDE has open.
#[derive(Default)]
struct TypedText(Option<String>);

impl TypedText {
    fn of(text: &str) -> Option<String> {
        (!text.trim().is_empty() && !is_generated_prompt(text) && !is_interrupt_marker(text))
            .then(|| text.to_string())
    }
}

impl<'de> Deserialize<'de> for TypedText {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Block<'a> {
            #[serde(rename = "type", borrow, default)]
            kind: Cow<'a, str>,
            #[serde(borrow, default)]
            text: Option<Cow<'a, str>>,
        }

        struct TypedTextVisitor;

        impl<'de> Visitor<'de> for TypedTextVisitor {
            type Value = TypedText;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("message content")
            }

            fn visit_str<E>(self, text: &str) -> Result<TypedText, E> {
                Ok(TypedText(TypedText::of(text)))
            }

            fn visit_seq<A: SeqAccess<'de>>(self, mut blocks: A) -> Result<TypedText, A::Error> {
                let mut typed = None;
                while typed.is_none() {
                    let Some(raw) = blocks.next_element::<&'de serde_json::value::RawValue>()?
                    else {
                        return Ok(TypedText(None));
                    };
                    if let Ok(block) = serde_json::from_str::<Block<'de>>(raw.get())
                        && block.kind == "text"
                    {
                        typed = block.text.as_deref().and_then(TypedText::of);
                    }
                }
                while blocks.next_element::<IgnoredAny>()?.is_some() {}
                Ok(TypedText(typed))
            }

            fn visit_unit<E>(self) -> Result<TypedText, E> {
                Ok(TypedText(None))
            }

            fn visit_map<A: MapAccess<'de>>(self, mut fields: A) -> Result<TypedText, A::Error> {
                while fields.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(TypedText(None))
            }
        }

        deserializer.deserialize_any(TypedTextVisitor)
    }
}

#[cfg(test)]
#[path = "transcript_tests.rs"]
mod tests;
