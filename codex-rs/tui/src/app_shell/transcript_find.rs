//! Search the retained conversation and show a short excerpt around each match.

use super::ShellState;
use super::TranscriptKind;
use super::selector::SelectorOption;
use super::selector::SelectorState;
use super::selector::SelectorValue;
use crate::text_input::EditableText;
use crate::text_input::text_input_action_from_key;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;

const QUERY_MAX_BYTES: usize = 256;
const MAX_RESULTS: usize = 50;

/// Lowercase bounded chunks so long tool output can be searched without making
/// a second copy of the entire message. Overlap covers a match crossing a chunk.
fn match_offset(text: &str, needle: &str, scratch: &mut String) -> Option<usize> {
    if needle.is_empty() {
        return Some(0);
    }
    let overlap = needle.len() * 4;
    let mut start = 0;
    while start < text.len() {
        let next = text.floor_char_boundary((start + 16 * 1024).min(text.len()));
        let end = text.ceil_char_boundary((next + overlap).min(text.len()));
        let chunk = &text[start..end];
        scratch.clear();
        if chunk.is_ascii() {
            scratch.push_str(chunk);
            scratch.make_ascii_lowercase();
        } else {
            scratch.extend(chunk.chars().flat_map(char::to_lowercase));
        }
        if let Some(offset) = scratch.find(needle) {
            if chunk.is_ascii() {
                return Some(start + offset);
            }
            let mut lowered = 0;
            for (index, ch) in chunk.char_indices() {
                lowered += ch.to_lowercase().map(char::len_utf8).sum::<usize>();
                if lowered > offset {
                    return Some(start + index);
                }
            }
        }
        start = next;
    }
    None
}

impl ShellState {
    pub(super) fn open_transcript_find(&mut self, query: &str) {
        self.show_transcript_find(EditableText::new(
            &query[..query.floor_char_boundary(QUERY_MAX_BYTES.min(query.len()))],
        ));
    }

    fn show_transcript_find(&mut self, query: EditableText) {
        let needle = query.text().to_lowercase();
        let mut scratch = String::new();
        let options = self
            .transcript
            .iter()
            .rev()
            .filter_map(|line| {
                let text = &line.text;
                let matched = match_offset(text, &needle, &mut scratch)?;
                let role = match line.kind {
                    TranscriptKind::User => "You",
                    TranscriptKind::Assistant => "Assistant",
                    TranscriptKind::Tool | TranscriptKind::Output | TranscriptKind::Diff => {
                        "Activity"
                    }
                    TranscriptKind::System => "System",
                    TranscriptKind::Separator => return None,
                    TranscriptKind::Error => "Error",
                };
                let start = text[..matched]
                    .char_indices()
                    .rev()
                    .nth(23)
                    .map_or(0, |(i, _)| i);
                let preview: String = text[start..]
                    .split_whitespace()
                    .flat_map(|word| word.chars().chain(std::iter::once(' ')))
                    .take(174)
                    .collect();
                Some(SelectorOption::new(
                    SelectorValue::TranscriptMatch(line.render_revision),
                    format!(
                        "{role}: {}",
                        preview.trim_end().chars().take(64).collect::<String>()
                    ),
                    preview
                        .trim_end()
                        .chars()
                        .skip(64)
                        .take(110)
                        .collect::<String>(),
                ))
            })
            .take(MAX_RESULTS)
            .collect();
        self.open_selector(SelectorState::new(
            format!("Find retained text: {}", query.text_with_cursor_window(35)),
            options,
        ));
        if let Some(selector) = self.selector.as_mut() {
            selector.set_key_hints(format!(
                "Type to search  wheel move  {} select  {} cancel",
                self.keybindings.hint("list", "accept", "Enter"),
                self.keybindings.hint("list", "cancel", "Esc")
            ));
        }
        self.transcript_find = Some(query);
    }

    pub(super) fn handle_transcript_find_key(&mut self, key: KeyEvent) -> bool {
        if self.selector.is_none() {
            self.transcript_find = None;
        }
        let Some(mut query) = self.transcript_find.take() else {
            return false;
        };
        let handled = if let Some(action) = text_input_action_from_key(key) {
            query.apply(action);
            true
        } else if let KeyCode::Char(ch) = key.code
            && !ch.is_control()
            && matches!(key.modifiers, KeyModifiers::NONE | KeyModifiers::SHIFT)
        {
            if query.text().len().saturating_add(ch.len_utf8()) <= QUERY_MAX_BYTES {
                query.insert_char(ch);
            }
            true
        } else {
            false
        };
        if handled {
            self.show_transcript_find(query);
        } else {
            self.transcript_find = Some(query);
        }
        handled
    }

    pub(super) fn paste_transcript_find(&mut self, text: &str) -> bool {
        if self.selector.is_none() {
            self.transcript_find = None;
        }
        let Some(mut query) = self.transcript_find.take() else {
            return false;
        };
        for ch in text.chars() {
            let ch = if ch.is_whitespace() { ' ' } else { ch };
            if ch.is_control() {
                continue;
            }
            if query.text().len().saturating_add(ch.len_utf8()) > QUERY_MAX_BYTES {
                break;
            }
            query.insert_char(ch);
        }
        self.show_transcript_find(query);
        true
    }

    pub(super) fn select_transcript_match(&mut self, revision: u64) {
        self.selector = None;
        self.transcript_find = None;
        let Some(index) = self
            .transcript
            .iter()
            .position(|line| line.render_revision == revision)
        else {
            self.show_hint(
                "That result changed or left the retained conversation. Search again with /find.",
            );
            return;
        };
        if let Some(start) = self.tool_group_start(index)
            && !self.transcript[start].tool_group_expanded
        {
            self.toggle_tool_group(start);
        }
        self.transcript_selection = Some(index);
        self.transcript_selection_needs_reveal.set(true);
        self.projects.error = None;
        self.dashboard_visible = false;
        self.show_hint("Search result selected; Esc returns to your draft");
    }
}
