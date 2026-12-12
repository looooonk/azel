//! Media selected on the client. Audio travels inline, including to remote runtimes.
//! The Video Understanding app opens its selected local path when the turn runs.
use codex_app_server_protocol::AudioReference;
use codex_app_server_protocol::ByteRange;
use codex_app_server_protocol::ImageReference;
use codex_app_server_protocol::TextElement;
use codex_app_server_protocol::UserInput;
use std::path::Path;
use std::path::PathBuf;
use std::sync::Arc;

pub(super) const VIDEO_PROMPT: &str = "Inspect the attached video with [$Video Understanding](app://connector_openai_video_tool). Local file ";

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum AttachmentContent {
    Image(Arc<str>),
    Audio(Arc<str>),
    Video(PathBuf),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct DraftAttachment {
    pub(super) label: String,
    pub(super) content: AttachmentContent,
}

impl DraftAttachment {
    pub(super) fn encoded_bytes(&self) -> usize {
        match &self.content {
            AttachmentContent::Image(url) | AttachmentContent::Audio(url) => url.len(),
            AttachmentContent::Video(_) => 0,
        }
    }

    pub(super) fn input(&self) -> UserInput {
        match &self.content {
            AttachmentContent::Image(url) => UserInput::Image {
                image: ImageReference::Inline {
                    url: url.to_string(),
                },
                detail: None,
            },
            AttachmentContent::Audio(url) => UserInput::Audio {
                audio: AudioReference::Inline {
                    url: url.to_string(),
                },
            },
            AttachmentContent::Video(path) => {
                let text = format!(
                    "{VIDEO_PROMPT}{}",
                    serde_json::Value::String(path.to_string_lossy().into_owned())
                );
                let element = TextElement::new(
                    ByteRange {
                        start: 0,
                        end: text.len(),
                    },
                    Some(format!("[Video: {}]", self.label)),
                );
                UserInput::Text {
                    text,
                    text_elements: vec![element],
                }
            }
        }
    }

    pub(super) fn from_input(input: &UserInput) -> Option<Self> {
        let (label, content) = match input {
            UserInput::Image {
                image: ImageReference::Inline { url },
                ..
            } => (
                "restored image".into(),
                AttachmentContent::Image(url.as_str().into()),
            ),
            UserInput::Audio {
                audio: AudioReference::Inline { url },
            } => (
                "restored audio".into(),
                AttachmentContent::Audio(url.as_str().into()),
            ),
            UserInput::Text {
                text,
                text_elements,
            } => {
                let path = video_path(text, text_elements)?;
                (file_label(&path), AttachmentContent::Video(path))
            }
            _ => return None,
        };
        Some(Self { label, content })
    }
}

pub(super) fn video_path(text: &str, elements: &[TextElement]) -> Option<PathBuf> {
    let [element] = elements else { return None };
    let path: PathBuf = serde_json::from_str(text.strip_prefix(VIDEO_PROMPT)?).ok()?;
    let label = format!("[Video: {}]", file_label(&path));
    (path.is_absolute() && element.placeholder() == Some(label.as_str())).then_some(path)
}

pub(super) fn file_label(path: &Path) -> String {
    path.file_name()
        .unwrap_or(path.as_os_str())
        .to_string_lossy()
        .into_owned()
}

pub(super) fn audio_mime(ext: &str) -> Option<&'static str> {
    match ext {
        "wav" | "wave" => Some("audio/wav"),
        "mp3" => Some("audio/mpeg"),
        "m4a" => Some("audio/mp4"),
        "ogg" | "oga" => Some("audio/ogg"),
        "weba" => Some("audio/webm"),
        _ => None,
    }
}

pub(super) fn is_video(ext: &str) -> bool {
    matches!(ext, "mp4" | "webm")
}

/// Terminals paste a dropped file as a literal or shell-quoted absolute path.
pub(super) fn dropped_paths(text: &str) -> Option<Vec<PathBuf>> {
    let text = text.trim();
    if !text.starts_with(['/', '\'', '"']) && !text.starts_with("file://") && !cfg!(windows) {
        return None;
    }
    let literal = Path::new(text);
    let paths = if literal.is_absolute() && literal.is_file() {
        vec![literal.to_owned()]
    } else {
        shlex::split(text)?
            .into_iter()
            .map(|name| {
                if name.starts_with("file://") {
                    url::Url::parse(&name).ok()?.to_file_path().ok()
                } else {
                    Some(PathBuf::from(name))
                }
            })
            .collect::<Option<Vec<_>>>()?
    };
    (!paths.is_empty()
        && paths.iter().all(|path| {
            let ext = path
                .extension()
                .and_then(|s| s.to_str())
                .unwrap_or_default()
                .to_ascii_lowercase();
            path.is_absolute()
                && (is_video(&ext)
                    || audio_mime(&ext).is_some()
                    || matches!(ext.as_str(), "png" | "jpg" | "jpeg" | "gif" | "webp"))
                && path.is_file()
        }))
    .then_some(paths)
}
