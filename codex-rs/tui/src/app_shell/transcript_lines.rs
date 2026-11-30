//! Adding, replacing, and scrolling transcript lines.

use super::ShellState;
use super::TRANSCRIPT_PAGE_SCROLL_STEP;
use super::TRANSCRIPT_SELECTION_STEP;
use super::ToolBlockStatus;
use super::TranscriptKind;
use super::TranscriptLine;
use super::is_unmodified_key_press;
use super::tool_groups;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;

impl ShellState {
    pub(super) fn handle_transcript_selection_key(&mut self, key: KeyEvent) -> Option<bool> {
        match key.code {
            KeyCode::Esc => {
                self.clear_transcript_selection();
                Some(false)
            }
            KeyCode::Enter => {
                if !self.open_selected_diff_view() && !self.open_selected_tool_output() {
                    self.copy_selected_transcript_with(crate::clipboard_copy::copy_to_clipboard);
                }
                Some(false)
            }
            KeyCode::Up => {
                self.move_transcript_selection_up(TRANSCRIPT_SELECTION_STEP);
                Some(false)
            }
            KeyCode::Down => {
                self.move_transcript_selection_down(TRANSCRIPT_SELECTION_STEP);
                Some(false)
            }
            KeyCode::PageUp => {
                self.scroll_transcript_up(TRANSCRIPT_PAGE_SCROLL_STEP);
                Some(false)
            }
            KeyCode::PageDown => {
                self.scroll_transcript_down(TRANSCRIPT_PAGE_SCROLL_STEP);
                Some(false)
            }
            KeyCode::Home => {
                self.select_first_transcript_item();
                Some(false)
            }
            KeyCode::End => {
                self.select_latest_transcript_item();
                Some(false)
            }
            KeyCode::Char('c') => {
                self.copy_selected_transcript_with(crate::clipboard_copy::copy_to_clipboard);
                Some(false)
            }
            KeyCode::Char('e') if is_unmodified_key_press(key) => {
                self.begin_rewind_edit();
                Some(false)
            }
            KeyCode::Tab | KeyCode::BackTab => {
                self.select_adjacent_tool_group(key.code);
                Some(false)
            }
            KeyCode::Char(' ') => {
                if let Some(start) = self
                    .transcript_selection
                    .and_then(|index| self.tool_group_start(index))
                {
                    self.toggle_tool_group(start);
                    self.transcript_selection = Some(start);
                    self.transcript_selection_needs_reveal.set(true);
                }
                Some(false)
            }
            KeyCode::Backspace
            | KeyCode::Left
            | KeyCode::Right
            | KeyCode::Delete
            | KeyCode::Insert
            | KeyCode::F(_)
            | KeyCode::Char(_)
            | KeyCode::Null
            | KeyCode::CapsLock
            | KeyCode::ScrollLock
            | KeyCode::NumLock
            | KeyCode::PrintScreen
            | KeyCode::Pause
            | KeyCode::Menu
            | KeyCode::KeypadBegin
            | KeyCode::Media(_)
            | KeyCode::Modifier(_) => Some(false),
        }
    }

    pub(super) fn scroll_transcript_up(&mut self, rows: usize) {
        let scroll = self.effective_transcript_scroll().saturating_add(rows);
        self.transcript_scroll = self.clamp_transcript_scroll(scroll);
        self.clear_transcript_viewport_anchor();
    }

    pub(super) fn scroll_transcript_down(&mut self, rows: usize) {
        self.transcript_scroll = self.effective_transcript_scroll().saturating_sub(rows);
        self.clear_transcript_viewport_anchor();
    }

    pub(super) fn scroll_transcript_to_top(&mut self) {
        self.transcript_scroll = self.transcript_scroll_max.get();
        self.clear_transcript_viewport_anchor();
    }

    pub(super) fn scroll_transcript_to_bottom(&mut self) {
        self.transcript_scroll = 0;
        self.clear_transcript_viewport_anchor();
    }

    pub(super) fn clamp_transcript_scroll(&self, scroll: usize) -> usize {
        scroll.min(self.transcript_scroll_max.get())
    }

    pub(super) fn effective_transcript_scroll(&self) -> usize {
        self.transcript_effective_scroll
            .get()
            .unwrap_or(self.transcript_scroll)
            .min(self.transcript_scroll_max.get())
    }

    pub(super) fn clear_transcript_viewport_anchor(&mut self) {
        self.transcript_effective_scroll.set(None);
        self.transcript_viewport_anchor.get_mut().take();
    }

    pub(super) fn clear_visible_transcript(&mut self) {
        self.clear_text_selections();
        self.transcript.clear();
        self.transcript_render_cache.get_mut().clear();
        self.clear_streaming_assistant();
        self.transcript_scroll = 0;
        self.clear_transcript_viewport_anchor();
        self.transcript_selection = None;
    }

    pub(super) fn push_system(&mut self, text: impl Into<String>) {
        self.push_line(TranscriptLine::new(TranscriptKind::System, text));
    }

    pub(super) fn push_user(&mut self, text: impl Into<String>) {
        self.push_line(TranscriptLine::new(TranscriptKind::User, text));
    }

    pub(super) fn push_user_with_client_id(
        &mut self,
        text: impl Into<String>,
        client_user_message_id: String,
    ) {
        self.upsert_line(
            TranscriptLine::new(TranscriptKind::User, text).item_id(client_user_message_id),
        );
    }

    pub(super) fn push_assistant(&mut self, text: impl Into<String>) {
        self.push_line(TranscriptLine::new(TranscriptKind::Assistant, text));
    }

    pub(super) fn push_assistant_for_item(&mut self, item_id: String, text: impl Into<String>) {
        self.upsert_line(TranscriptLine::new(TranscriptKind::Assistant, text).item_id(item_id));
    }

    pub(super) fn push_tool_with_status(
        &mut self,
        text: impl Into<String>,
        status: ToolBlockStatus,
    ) {
        self.push_line(TranscriptLine::new(TranscriptKind::Tool, text).tool_status(status));
    }

    pub(super) fn push_tool_with_status_for_item(
        &mut self,
        item_id: impl Into<String>,
        text: impl Into<String>,
        status: ToolBlockStatus,
        tool_action: Option<tool_groups::ToolAction>,
    ) {
        let item_id = item_id.into();
        let text = text.into();
        self.update_open_tool_output_title(&item_id, &text, status);
        let mut line = TranscriptLine::new(TranscriptKind::Tool, text)
            .tool_status(status)
            .item_id(item_id);
        line.tool_action = tool_action;
        self.upsert_line(line);
    }

    #[cfg(test)]
    pub(super) fn push_diff(&mut self, text: impl Into<String>) {
        self.push_diff_with_status(text, ToolBlockStatus::Success);
    }

    pub(super) fn push_diff_with_status(
        &mut self,
        text: impl Into<String>,
        status: ToolBlockStatus,
    ) {
        self.push_line(TranscriptLine::new(TranscriptKind::Diff, text).tool_status(status));
    }

    pub(super) fn push_diff_with_status_for_item(
        &mut self,
        item_id: impl Into<String>,
        text: impl Into<String>,
        status: ToolBlockStatus,
    ) {
        self.upsert_line(
            TranscriptLine::new(TranscriptKind::Diff, text)
                .tool_status(status)
                .item_id(item_id),
        );
    }

    pub(super) fn show_hint(&mut self, text: impl Into<String>) {
        self.input_hint = Some(text.into());
    }

    pub(super) fn record_decision(&mut self, category: &str, decision: &str, title: &str) {
        tracing::debug!(category, decision, title, "request resolved");
    }

    pub(super) fn push_error(&mut self, text: impl Into<String>) {
        self.input_hint = None;
        let mut text = text.into();
        if text.trim_start().starts_with('{')
            && let Ok(envelope) = serde_json::from_str::<serde_json::Value>(&text)
            && let Some(message) = envelope
                .pointer("/error/message")
                .and_then(|value| value.as_str())
            && !message.trim().is_empty()
        {
            text = message.to_owned();
        }
        self.push_line(TranscriptLine::new(TranscriptKind::Error, text));
    }

    pub(super) fn push_line(&mut self, line: TranscriptLine) {
        if self.transcript.back() == Some(&line) {
            return;
        }
        self.transcript.push_back(line);
        self.trim_transcript();
    }

    pub(super) fn upsert_line(&mut self, mut line: TranscriptLine) {
        if let Some(item_id) = line.item_id.as_deref()
            && let Some(existing) = self.transcript.iter_mut().rev().find(|existing| {
                existing.item_id.as_deref() == Some(item_id)
                    && (existing.kind == line.kind
                        || (line.kind == TranscriptKind::Diff
                            && matches!(
                                existing.tool_action,
                                Some(tool_groups::ToolAction::ApprovalReview)
                            )))
            })
        {
            line.tool_group_expanded = existing.tool_group_expanded;
            line.approvals = std::mem::take(&mut existing.approvals);
            if line.kind == existing.kind && line.tool_action.is_none() {
                line.tool_action = existing.tool_action.take();
            }
            *existing = line;
            self.trim_transcript();
            return;
        }

        if let Some(item_id) = line.item_id.as_deref() {
            let insert_at = match line.kind {
                TranscriptKind::Output | TranscriptKind::Error => self
                    .transcript
                    .iter()
                    .rposition(|existing| existing.item_id.as_deref() == Some(item_id))
                    .map(|index| index.saturating_add(1)),
                TranscriptKind::Tool => self.transcript.iter().position(|existing| {
                    existing.kind == TranscriptKind::Output
                        && existing.item_id.as_deref() == Some(item_id)
                }),
                TranscriptKind::System
                | TranscriptKind::User
                | TranscriptKind::Assistant
                | TranscriptKind::Diff
                | TranscriptKind::Separator => None,
            };
            if let Some(insert_at) = insert_at {
                self.clear_transcript_text_selection();
                if let Some(selected) = self.transcript_selection
                    && insert_at <= selected
                {
                    self.transcript_selection = Some(selected.saturating_add(1));
                }
                self.transcript.insert(insert_at, line);
                self.trim_transcript();
                return;
            }
        }

        self.push_line(line);
    }
}
