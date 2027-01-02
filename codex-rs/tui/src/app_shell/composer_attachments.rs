use super::super::media_attachment::DraftAttachment;
use super::ComposerState;
use codex_app_server_protocol::UserInput;

impl ComposerState {
    pub(in crate::app_shell) fn attachments(&self) -> &[DraftAttachment] {
        &self.attachments
    }

    pub(in crate::app_shell) fn has_attachments(&self) -> bool {
        !self.attachments.is_empty()
    }

    pub(in crate::app_shell) fn attachment_count(&self) -> usize {
        self.attachments.len()
    }

    pub(in crate::app_shell) fn attachment_bytes(&self) -> usize {
        self.attachments
            .iter()
            .map(DraftAttachment::encoded_bytes)
            .sum()
    }

    pub(in crate::app_shell) fn attachment_summary(&self) -> String {
        self.attachments
            .iter()
            .enumerate()
            .map(|(index, image)| format!("[{}: {}]", index + 1, image.label))
            .collect::<Vec<_>>()
            .join(" ")
    }

    pub(in crate::app_shell) fn attach_media(&mut self, attachments: Vec<DraftAttachment>) {
        self.attachments.extend(attachments);
    }

    pub(in crate::app_shell) fn clear_attachments(&mut self) {
        self.attachments.clear();
    }

    pub(in crate::app_shell) fn remove_attachment(&mut self, index: usize) -> bool {
        if index >= self.attachments.len() {
            return false;
        }
        self.attachments.remove(index);
        true
    }

    pub(in crate::app_shell) fn submission_items(&self, prompt: &str) -> Vec<UserInput> {
        let mut items = Vec::new();
        if !prompt.trim().is_empty() {
            items.push(UserInput::Text {
                text: prompt.to_string(),
                text_elements: Vec::new(),
            });
        }
        items.extend(self.attachments.iter().map(DraftAttachment::input));
        items
    }

    pub(in crate::app_shell) fn restore_input_attachments(&mut self, items: &[UserInput]) {
        let attachments = items
            .iter()
            .filter_map(DraftAttachment::from_input)
            .collect::<Vec<_>>();
        self.restore_queued_attachments(attachments);
    }

    pub(in crate::app_shell) fn restore_queued_attachments(
        &mut self,
        attachments: Vec<DraftAttachment>,
    ) {
        let destination = self
            .queued_index
            .and(self.draft_before_queue.as_mut())
            .map_or(&mut self.attachments, |draft| &mut draft.attachments);
        destination.splice(..0, attachments);
    }
}
