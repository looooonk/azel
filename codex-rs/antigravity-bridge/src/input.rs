//! Converts what the user sent into ACP prompt content.

use crate::host::BridgeError;
use azel_antigravity::protocol::ContentBlock;
use base64::Engine;
use codex_app_server_protocol::ImageReference;
use codex_app_server_protocol::UserInput;
use std::path::Path;

/// Converts Azel's user input into prompt content blocks. File mentions and
/// skills become `@path` and `/name` in the text, as in Antigravity's own
/// prompt box; images become image blocks.
///
/// # Errors
///
/// Fails for input Antigravity cannot take from Azel: audio, uploaded image
/// files, and images that cannot be read.
pub(crate) fn prompt_blocks(input: &[UserInput]) -> Result<Vec<ContentBlock>, BridgeError> {
    let mut blocks = Vec::new();
    let mut text = String::new();
    for item in input {
        match item {
            UserInput::Text { text: part, .. } => text.push_str(part),
            UserInput::Mention { path, .. } => {
                text.push('@');
                text.push_str(path);
            }
            UserInput::Skill { name, .. } => {
                text.push('/');
                text.push_str(name);
            }
            UserInput::LocalImage { path, .. } => blocks.push(image_file(path)?),
            UserInput::Image {
                image: ImageReference::Inline { url },
                ..
            } => blocks.push(data_url(url).ok_or_else(|| {
                BridgeError::Unsupported("Antigravity takes images only as data URLs".to_string())
            })?),
            UserInput::Image {
                image: ImageReference::File { .. },
                ..
            } => {
                return Err(BridgeError::Unsupported(
                    "Antigravity sessions cannot attach uploaded image files".to_string(),
                ));
            }
            UserInput::Audio { .. } | UserInput::LocalAudio { .. } => {
                return Err(BridgeError::Unsupported(
                    "Antigravity sessions do not accept audio".to_string(),
                ));
            }
        }
    }
    if !text.is_empty() || blocks.is_empty() {
        blocks.insert(0, ContentBlock::Text { text });
    }
    Ok(blocks)
}

fn image_file(path: &Path) -> Result<ContentBlock, BridgeError> {
    let bytes = std::fs::read(path)?;
    let mime_type = match path
        .extension()
        .and_then(|ext| ext.to_str())
        .map(str::to_ascii_lowercase)
        .as_deref()
    {
        Some("jpg" | "jpeg") => "image/jpeg",
        Some("gif") => "image/gif",
        Some("webp") => "image/webp",
        _ => "image/png",
    };
    Ok(ContentBlock::Image {
        data: base64::engine::general_purpose::STANDARD.encode(bytes),
        mime_type: mime_type.to_string(),
    })
}

/// Reads a `data:<type>;base64,<data>` URL.
fn data_url(url: &str) -> Option<ContentBlock> {
    let (header, data) = url.strip_prefix("data:")?.split_once(',')?;
    let mime_type = header.strip_suffix(";base64")?;
    Some(ContentBlock::Image {
        data: data.to_string(),
        mime_type: mime_type.to_string(),
    })
}

#[cfg(test)]
#[path = "input_tests.rs"]
mod tests;
