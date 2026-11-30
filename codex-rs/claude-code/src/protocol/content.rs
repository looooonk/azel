//! Message content shared by assistant, user, and streaming messages.

use serde::Deserialize;
use serde::Deserializer;
use serde_json::Value;

/// One block of message content.
///
/// Block types Azel does not model decode to [`ContentBlock::Other`] with the
/// original JSON, so new block types never break a message.
#[derive(Debug, Clone, PartialEq)]
pub enum ContentBlock {
    Text {
        text: String,
    },
    Thinking {
        thinking: String,
    },
    /// Reasoning the API returned encrypted; it has no displayable text.
    RedactedThinking,
    ToolUse {
        id: String,
        name: String,
        input: Value,
    },
    ToolResult {
        tool_use_id: String,
        /// A string or a list of content blocks, as the tool produced it.
        content: Value,
        is_error: bool,
    },
    Image {
        source: Value,
    },
    Other {
        kind: String,
        raw: Value,
    },
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum KnownBlock {
    Text {
        text: String,
    },
    Thinking {
        thinking: String,
    },
    RedactedThinking {},
    ToolUse {
        id: String,
        name: String,
        input: Value,
    },
    ToolResult {
        tool_use_id: String,
        #[serde(default)]
        content: Value,
        #[serde(default)]
        is_error: bool,
    },
    Image {
        source: Value,
    },
}

impl ContentBlock {
    fn from_value(raw: Value) -> Self {
        match KnownBlock::deserialize(&raw) {
            Ok(KnownBlock::Text { text }) => Self::Text { text },
            Ok(KnownBlock::Thinking { thinking }) => Self::Thinking { thinking },
            Ok(KnownBlock::RedactedThinking {}) => Self::RedactedThinking,
            Ok(KnownBlock::ToolUse { id, name, input }) => Self::ToolUse { id, name, input },
            Ok(KnownBlock::ToolResult {
                tool_use_id,
                content,
                is_error,
            }) => Self::ToolResult {
                tool_use_id,
                content,
                is_error,
            },
            Ok(KnownBlock::Image { source }) => Self::Image { source },
            Err(_) => Self::Other {
                kind: type_name(&raw),
                raw,
            },
        }
    }
}

impl<'de> Deserialize<'de> for ContentBlock {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Value::deserialize(deserializer).map(Self::from_value)
    }
}

/// Deserializes message content that may be a plain string or a block list.
pub(super) fn content_list<'de, D: Deserializer<'de>>(
    deserializer: D,
) -> Result<Vec<ContentBlock>, D::Error> {
    Ok(match Value::deserialize(deserializer)? {
        Value::String(text) => vec![ContentBlock::Text { text }],
        Value::Array(blocks) => blocks.into_iter().map(ContentBlock::from_value).collect(),
        Value::Null => Vec::new(),
        other => vec![ContentBlock::from_value(other)],
    })
}

/// An incremental change to the content block at a streaming index.
#[derive(Debug, Clone, PartialEq)]
pub enum ContentDelta {
    Text(String),
    Thinking(String),
    /// A fragment of a tool call's JSON input.
    InputJson(String),
    /// The signature that closes a thinking block; it carries no display text.
    Signature,
    Other {
        kind: String,
        raw: Value,
    },
}

#[derive(Deserialize)]
#[serde(tag = "type")]
enum KnownDelta {
    #[serde(rename = "text_delta")]
    Text { text: String },
    #[serde(rename = "thinking_delta")]
    Thinking { thinking: String },
    #[serde(rename = "input_json_delta")]
    InputJson { partial_json: String },
    #[serde(rename = "signature_delta")]
    Signature {},
}

impl<'de> Deserialize<'de> for ContentDelta {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = Value::deserialize(deserializer)?;
        Ok(match KnownDelta::deserialize(&raw) {
            Ok(KnownDelta::Text { text }) => Self::Text(text),
            Ok(KnownDelta::Thinking { thinking }) => Self::Thinking(thinking),
            Ok(KnownDelta::InputJson { partial_json }) => Self::InputJson(partial_json),
            Ok(KnownDelta::Signature {}) => Self::Signature,
            Err(_) => Self::Other {
                kind: type_name(&raw),
                raw,
            },
        })
    }
}

/// Token counts reported for a model response or a whole turn.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
#[serde(default)]
pub struct Usage {
    #[serde(deserialize_with = "count")]
    pub input_tokens: u64,
    #[serde(deserialize_with = "count")]
    pub output_tokens: u64,
    #[serde(deserialize_with = "count")]
    pub cache_creation_input_tokens: u64,
    #[serde(deserialize_with = "count")]
    pub cache_read_input_tokens: u64,
}

/// Treats a `null` counter as zero instead of rejecting the whole message.
fn count<'de, D: Deserializer<'de>>(deserializer: D) -> Result<u64, D::Error> {
    Ok(Option::<u64>::deserialize(deserializer)?.unwrap_or_default())
}

pub(super) fn type_name(raw: &Value) -> String {
    raw.get("type")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string()
}
