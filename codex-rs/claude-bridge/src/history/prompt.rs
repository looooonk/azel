//! Tells the prompts a user typed from the user-role text Claude Code writes
//! into a transcript itself.

use codex_app_server_protocol::ImageReference;
use codex_app_server_protocol::UserInput;
use serde_json::Value;
use std::borrow::Cow;

/// Restores the user's own text and images in transcript order. Adjacent text
/// blocks share a text input, as they did in text-only histories.
pub(super) fn inputs(content: &Value) -> Vec<UserInput> {
    let blocks = content
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or(std::slice::from_ref(content));
    let mut inputs = Vec::new();
    for block in blocks {
        let text = match block {
            Value::String(text) => Some(text.as_str()),
            _ if block["type"] == "text" => block["text"].as_str(),
            _ => None,
        };
        if let Some(part) = text.and_then(typed_part) {
            if let Some(UserInput::Text { text, .. }) = inputs.last_mut() {
                text.push('\n');
                text.push_str(&part);
            } else {
                inputs.push(UserInput::Text {
                    text: part.into_owned(),
                    text_elements: Vec::new(),
                });
            }
        } else if block["type"] == "image"
            && block["source"]["type"] == "base64"
            && let Some(media_type) = block["source"]["media_type"].as_str()
            && media_type.starts_with("image/")
            && let Some(data) = block["source"]["data"]
                .as_str()
                .filter(|data| !data.is_empty())
        {
            inputs.push(UserInput::Image {
                image: ImageReference::Inline {
                    url: format!("data:{media_type};base64,{data}"),
                },
                detail: None,
            });
        }
    }
    inputs
}

/// Whether a user-role message is the marker Claude Code records when the
/// user stops a turn, which is not something the user typed.
pub(super) fn is_interruption(content: &Value) -> bool {
    text_blocks(content).any(azel_claude_code::is_interrupt_marker)
        && !text_blocks(content).any(|text| typed_part(text).is_some())
}

/// The text parts of a message: the string itself, or its text blocks.
pub(super) fn text_blocks(content: &Value) -> impl Iterator<Item = &str> {
    let (text, blocks) = match content {
        Value::String(text) => (Some(text.as_str()), None),
        Value::Array(blocks) => (None, Some(blocks)),
        _ => (None, None),
    };
    let blocks = blocks
        .into_iter()
        .flatten()
        .filter(|block| block.get("type").and_then(Value::as_str) == Some("text"))
        .filter_map(|block| block.get("text").and_then(Value::as_str));
    text.into_iter().chain(blocks)
}

/// One piece of user-role text as the user typed it. Local command output,
/// caveats, IDE context, and reminders are not prompts, but markup the user
/// typed or pasted is.
fn typed_part(text: &str) -> Option<Cow<'_, str>> {
    let trimmed = text.trim();
    if trimmed.is_empty() || azel_claude_code::is_interrupt_marker(trimmed) {
        return None;
    }
    if !azel_claude_code::is_generated_prompt(trimmed) {
        return Some(Cow::Borrowed(text));
    }
    let name = tag_value(trimmed, "command-name")?;
    let args = tag_value(trimmed, "command-args").unwrap_or_default();
    Some(Cow::Owned(format!("{name} {args}").trim().to_string()))
}

fn tag_value(text: &str, tag: &str) -> Option<String> {
    let open = format!("<{tag}>");
    let close = format!("</{tag}>");
    let start = text.find(&open)? + open.len();
    let end = text[start..].find(&close)? + start;
    Some(text[start..end].trim().to_string())
}
