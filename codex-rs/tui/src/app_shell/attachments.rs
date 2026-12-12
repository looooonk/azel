use super::ShellState;
use super::media_attachment::AttachmentContent;
use super::media_attachment::DraftAttachment;
use super::media_attachment::audio_mime;
use super::media_attachment::file_label;
use super::media_attachment::is_video;
use codex_protocol::openai_models::InputModality;
use codex_utils_image::PromptImageMode;
use color_eyre::Result;
use color_eyre::eyre::WrapErr;
use color_eyre::eyre::bail;
use std::io::Read;
use std::path::Path;
use std::path::PathBuf;

const MAX_ATTACHMENTS: usize = 10;
const MAX_IMAGE_BYTES: usize = 20 * 1024 * 1024;
const MAX_ENCODED_ATTACHMENTS_BYTES: usize = 64 * 1024 * 1024;

fn load_image(path: &Path, bytes: Vec<u8>) -> Result<DraftAttachment> {
    if bytes.len() > MAX_IMAGE_BYTES {
        bail!(
            "image exceeds the 20 MiB attachment limit: {}",
            path.display()
        );
    }
    let image = codex_utils_image::load_for_prompt_bytes(path, bytes, PromptImageMode::Original)?;
    if image.bytes.len() > MAX_IMAGE_BYTES {
        bail!(
            "encoded image exceeds the 20 MiB attachment limit: {}",
            path.display()
        );
    }
    Ok(DraftAttachment {
        label: file_label(path),
        content: AttachmentContent::Image(image.into_data_url().into()),
    })
}

fn load_attachment(path: &Path) -> Result<DraftAttachment> {
    let ext = path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();
    let metadata = path
        .metadata()
        .wrap_err_with(|| format!("cannot inspect {}", path.display()))?;
    if !metadata.is_file() {
        bail!("select a regular media file");
    }
    if is_video(&ext) {
        if metadata.len() > 512 * 1024 * 1024 {
            bail!("video exceeds the 512 MB attachment limit");
        }
        return Ok(DraftAttachment {
            label: file_label(path),
            content: AttachmentContent::Video(path.canonicalize()?),
        });
    }
    let mime = audio_mime(&ext);
    let limit = if mime.is_some() {
        codex_protocol::models::MAX_PROMPT_AUDIO_INPUT_BYTES
    } else {
        MAX_IMAGE_BYTES
    };
    if metadata.len() > limit as u64 {
        bail!(
            "attachment exceeds the {} MiB file limit",
            limit / 1024 / 1024
        );
    }
    let mut bytes = Vec::new();
    let file = std::fs::File::open(path)?;
    file.take(limit as u64 + 1).read_to_end(&mut bytes)?;
    if bytes.len() > limit {
        bail!("attachment exceeded its size limit while reading");
    }
    if let Some(mime) = mime {
        return Ok(DraftAttachment {
            label: file_label(path),
            content: AttachmentContent::Audio(
                codex_utils_image::data_url_from_bytes(mime, &bytes).into(),
            ),
        });
    }
    load_image(path, bytes)
}

impl ShellState {
    pub(super) async fn attach_media_paths(&mut self, paths: Vec<PathBuf>) -> Result<()> {
        if paths.is_empty() {
            return Ok(());
        }
        if self.composer.attachment_count().saturating_add(paths.len()) > MAX_ATTACHMENTS {
            bail!("a message can contain at most {MAX_ATTACHMENTS} attachments");
        }
        let mut remaining =
            MAX_ENCODED_ATTACHMENTS_BYTES.saturating_sub(self.composer.attachment_bytes());
        let attachments = tokio::task::spawn_blocking(move || {
            let mut attachments = Vec::with_capacity(paths.len());
            for path in paths {
                let attachment = load_attachment(&path)?;
                if attachment.encoded_bytes() > remaining {
                    bail!("attachments in one message must fit within 64 MiB after encoding");
                }
                remaining -= attachment.encoded_bytes();
                attachments.push(attachment);
            }
            Ok::<_, color_eyre::Report>(attachments)
        })
        .await
        .wrap_err("attachment loading failed")??;
        self.composer.attach_media(attachments);
        Ok(())
    }

    pub(super) async fn run_attach_command(&mut self, args: &str) -> Result<()> {
        if args.is_empty() && self.composer.has_attachments() {
            self.show_command_report("Attachments", self.composer.attachment_summary());
            return Ok(());
        }
        let paths = shlex::split(args).filter(|paths| !paths.is_empty());
        let Some(paths) = paths else {
            self.show_command_report(
                "Attach media",
                "/attach <path> [path …]\nQuote paths that contain spaces.",
            );
            return Ok(());
        };
        if self.composer.queued_edit_position().is_some() {
            self.show_hint("finish editing the queued message before attaching files");
            return Ok(());
        }
        let directory = if self.resume_cwd_runtime.uses_remote_workspace_or_environment {
            self.resume_cwd_runtime.launch_cwd.as_path()
        } else {
            Path::new(&self.cwd)
        };
        let paths = paths.into_iter().map(|path| directory.join(path)).collect();
        match self.attach_media_paths(paths).await {
            Ok(()) => self.show_hint("Media attached"),
            Err(error) => self.command_feedback("Attachment failed", error.to_string()),
        }
        Ok(())
    }

    pub(super) fn run_detach_command(&mut self, args: &str) -> Result<()> {
        if args.is_empty() || args == "all" {
            self.composer.clear_attachments();
            self.show_hint("attachments removed from draft");
        } else if let Ok(index) = args.parse::<usize>() {
            if index == 0 || !self.composer.remove_attachment(index.saturating_sub(1)) {
                self.show_hint("attachment number is outside the attachment list");
            }
        } else {
            self.show_hint("usage: /detach [number|all]");
        }
        Ok(())
    }

    pub(super) async fn paste_image(&mut self) {
        if self.composer.queued_edit_position().is_some()
            || self.composer.attachment_count() >= MAX_ATTACHMENTS
        {
            self.show_hint(
                "finish the queued edit or remove an attachment before pasting an image",
            );
            return;
        }
        let image = tokio::task::spawn_blocking(|| {
            let bytes = crate::clipboard_paste::paste_image_as_png()?;
            load_image(Path::new("clipboard.png"), bytes)
        })
        .await;
        match image {
            Ok(Ok(image))
                if self.composer.attachment_bytes() + image.encoded_bytes()
                    > MAX_ENCODED_ATTACHMENTS_BYTES =>
            {
                self.show_hint("attachments in one message must fit within 64 MiB after encoding");
            }
            Ok(Ok(image)) => {
                self.composer.attach_media(vec![image]);
                self.show_hint(self.composer.attachment_summary());
            }
            Ok(Err(error)) => self.show_hint(error.to_string()),
            Err(error) => self.show_hint(format!("clipboard image could not be read: {error}")),
        }
    }

    pub(super) fn reject_unsupported_attachments(&mut self) -> bool {
        if self.composer.attachment_count() > MAX_ATTACHMENTS
            || self.composer.attachment_bytes() > MAX_ENCODED_ATTACHMENTS_BYTES
        {
            self.show_hint(
                "draft exceeds the attachment limit; use /detach to remove files before sending",
            );
            return true;
        }
        let model = self
            .available_models
            .iter()
            .find(|model| model.model == self.model);
        for attachment in self.composer.attachments() {
            let reason = match &attachment.content {
                AttachmentContent::Video(_)
                    if self.resume_cwd_runtime.uses_remote_workspace_or_environment =>
                {
                    Some("Video Understanding needs access to the selected file on this computer")
                }
                AttachmentContent::Audio(_) | AttachmentContent::Video(_)
                    if self.harness() != crate::harness::Harness::Codex =>
                {
                    Some("select Codex to send audio or video attachments")
                }
                AttachmentContent::Video(_)
                    if model.is_none_or(|m| {
                        !m.input_modalities.contains(&InputModality::Audio)
                            || !m.input_modalities.contains(&InputModality::Image)
                    }) =>
                {
                    Some("select a model with audio and image support to send this video")
                }
                AttachmentContent::Audio(_)
                    if model
                        .is_none_or(|m| !m.input_modalities.contains(&InputModality::Audio)) =>
                {
                    Some("select a model with audio support to send this recording")
                }
                AttachmentContent::Image(_)
                    if model
                        .is_some_and(|m| !m.input_modalities.contains(&InputModality::Image)) =>
                {
                    Some("this model does not accept images; switch models or use /detach")
                }
                _ => None,
            };
            if let Some(reason) = reason {
                self.show_hint(reason);
                return true;
            }
        }
        false
    }
}

#[cfg(test)]
#[path = "attachments_tests.rs"]
mod tests;
