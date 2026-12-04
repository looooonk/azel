//! Converts what the user sent into Claude Code input.

use azel_claude_code::protocol::ImageSource;
use azel_claude_code::protocol::InputContent;
use codex_app_server_protocol::ImageReference;
use codex_app_server_protocol::UserInput;

/// Converts Azel's user input into Claude Code content blocks.
pub(super) fn input_blocks(input: &[UserInput]) -> Vec<InputContent> {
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
            UserInput::LocalImage { path, .. } => match image_block(path) {
                Ok(image) => blocks.push(image),
                Err(error) => tracing::warn!("could not attach {}: {error}", path.display()),
            },
            UserInput::Image {
                image: ImageReference::Inline { url },
                ..
            } => {
                if let Some(image) = data_url_block(url) {
                    blocks.push(image);
                }
            }
            UserInput::Image {
                image: ImageReference::File { .. },
                ..
            } => tracing::warn!("Claude Code sessions cannot attach uploaded image files"),
            UserInput::Audio { .. } | UserInput::LocalAudio { .. } => {}
        }
    }
    if !text.is_empty() || blocks.is_empty() {
        blocks.insert(0, InputContent::Text { text });
    }
    blocks
}

fn image_block(path: &std::path::Path) -> std::io::Result<InputContent> {
    use base64::Engine;
    let bytes = std::fs::read(path)?;
    let media_type = match path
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
    Ok(InputContent::Image {
        source: ImageSource::Base64 {
            media_type: media_type.to_string(),
            data: base64::engine::general_purpose::STANDARD.encode(bytes),
        },
    })
}

fn data_url_block(url: &str) -> Option<InputContent> {
    let rest = url.strip_prefix("data:")?;
    let (media_type, data) = rest.split_once(";base64,")?;
    Some(InputContent::Image {
        source: ImageSource::Base64 {
            media_type: media_type.to_string(),
            data: data.to_string(),
        },
    })
}
