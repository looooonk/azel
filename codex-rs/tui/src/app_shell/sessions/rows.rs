//! Session-list headers, rows, and their highlight styles.

use super::SessionListState;
use super::SessionRow;
use crate::app_shell::dashboard::MORE_BUTTON;
use crate::app_shell::dashboard::dashboard_action_row;
use crate::app_shell::dashboard::dashboard_value;
use crate::app_shell::design::palette;
use crate::app_shell::design::selection_style;
use crate::harness::Harness;
use codex_app_server_protocol::Thread;
use codex_protocol::ThreadId;
use ratatui::style::Style;
use ratatui::style::Styled;
use ratatui::style::Stylize;
use ratatui::text::Line;
use std::path::PathBuf;
use unicode_width::UnicodeWidthStr;

impl SessionListState {
    pub(in crate::app_shell) fn header_lines(&self, width: usize) -> Vec<Line<'static>> {
        let mut lines = Vec::new();
        if self.show_archived {
            let more = if self.has_more() { "+" } else { "" };
            let count = if self.search_active && !self.search_query.text().trim().is_empty() {
                format!(
                    "{} shown / {}{more} loaded",
                    self.rows.len(),
                    self.all_rows.len()
                )
            } else {
                format!("{}{more} sessions", self.rows.len())
            };
            lines.push(Line::from(vec![
                "Archived".fg(palette::text()).bold(),
                "  ".into(),
                count.fg(palette::muted()),
            ]));
        } else {
            let mut recents = vec!["Recents".fg(palette::text()).bold()];
            if self.shows_harnesses() {
                recents.extend([
                    "   ".into(),
                    harness_mark(Harness::Codex),
                    " Codex  ".fg(palette::muted()),
                    harness_mark(Harness::ClaudeCode),
                    " Claude Code".fg(palette::muted()),
                ]);
            }
            lines.push(Line::from(recents));
            lines.push(Line::from(vec![
                "+ New session".fg(palette::text()),
                "  Ctrl+N".fg(palette::muted()),
                if self.focused && self.open_rows.len() > 1 {
                    "  x close".fg(palette::muted())
                } else {
                    Default::default()
                },
            ]));
        }
        if self.search_active || !self.search_query.is_empty() {
            let (label, hint) = if self.search_active {
                ("filter*", "  · Enter search all")
            } else {
                ("search", "  · server results")
            };
            let query = if self.search_active {
                self.search_query.text_with_cursor_window(
                    width
                        .saturating_sub(label.len() + 1 + UnicodeWidthStr::width(hint))
                        .max(1),
                )
            } else {
                self.search_query.text().to_string()
            };
            lines.push(Line::from(vec![
                label.fg(palette::cyan()),
                " ".into(),
                dashboard_value(
                    &query,
                    width,
                    label.len() + 1 + UnicodeWidthStr::width(hint),
                )
                .fg(palette::text()),
                hint.fg(palette::muted()),
            ]));
        }
        if let Some(draft) = &self.rename_draft {
            let draft = draft.text_with_cursor_window(width.saturating_sub(8).max(1));
            lines.push(Line::from(vec![
                "rename*".fg(palette::cyan()),
                " ".into(),
                dashboard_value(&draft, width, /*prefix_width*/ 8).fg(palette::text()),
            ]));
        }
        if let Some(error) = &self.last_error {
            lines.push(Line::from(
                dashboard_value(error, width, /*prefix_width*/ 0).fg(palette::error()),
            ));
        } else if !self.loaded {
            lines.push(Line::from("loading sessions".fg(palette::muted())));
        } else if self.rows.is_empty() {
            lines.push(Line::from("no matching sessions".fg(palette::muted())));
        }

        lines
    }

    pub(in crate::app_shell) fn chat_lines(
        &self,
        width: usize,
        visible: usize,
        focused: bool,
        shell: &crate::app_shell::ShellState,
    ) -> Vec<Line<'static>> {
        self.visible_rows.set(visible);
        let top = self.normalized_scroll_top(visible);
        if visible > 0 {
            self.scroll_top.set(top);
        }
        let harnesses = self.shows_harnesses();
        self.rows
            .iter()
            .enumerate()
            .skip(top)
            .take(visible)
            .map(|(index, row)| {
                let line = row_line(
                    row,
                    harnesses,
                    focused && index == self.selected,
                    !self.show_archived,
                    width,
                    row.external_writer || shell.projects.failed_resumes.contains(&row.thread_id),
                    shell.session_marker(row.thread_id),
                );
                if shell.thread_id == row.thread_id {
                    highlight_active_chat(line)
                } else {
                    line
                }
            })
            .collect()
    }
}

impl SessionListState {
    /// Whether the list mixes harnesses, so rows need a harness mark.
    pub(in crate::app_shell) fn shows_harnesses(&self) -> bool {
        self.rows
            .iter()
            .chain(&self.open_rows)
            .any(|row| row.harness == Harness::ClaudeCode)
    }
}

impl SessionRow {
    pub(in crate::app_shell) fn new_chat(
        thread_id: ThreadId,
        title: String,
        cwd: PathBuf,
        harness: Harness,
    ) -> Self {
        Self {
            thread_id,
            title,
            preview: String::new(),
            last_message_at_ms: None,
            cwd,
            external_writer: false,
            harness,
        }
    }

    pub(super) fn from_thread(thread: Thread) -> Option<Self> {
        let thread_id = ThreadId::from_string(&thread.id).ok()?;
        let title = thread
            .name
            .or_else(|| {
                let preview = thread.preview.trim();
                (!preview.is_empty()).then(|| preview.to_string())
            })
            .unwrap_or_else(|| "untitled thread".to_string());
        let preview = if thread.preview.trim().is_empty() {
            "(no message yet)".to_string()
        } else {
            thread.preview.trim().to_string()
        };
        Some(Self {
            thread_id,
            title,
            last_message_at_ms: (!thread.preview.trim().is_empty()).then_some(
                thread
                    .recency_at
                    .unwrap_or(thread.created_at)
                    .saturating_mul(1000),
            ),
            preview,
            cwd: thread.cwd.to_path_buf(),
            external_writer: thread.extra.is_some_and(|extra| extra.external_writer),
            harness: Harness::of_provider(&thread.model_provider),
        })
    }

    pub(super) fn matches_search(&self, query: &str) -> bool {
        self.title.contains(query) || self.preview.contains(query)
    }
}

/// The colored glyph that marks which harness runs a session.
pub(in crate::app_shell) fn harness_mark(harness: Harness) -> ratatui::text::Span<'static> {
    match harness {
        Harness::Codex => harness.icon().fg(palette::cyan()),
        Harness::ClaudeCode => harness.icon().fg(palette::warning()),
    }
}

pub(in crate::app_shell) fn row_highlight() -> Style {
    let highlight = Style::new().bg(palette::border());
    if crossterm::style::Colored::ansi_color_disabled_memoized() {
        highlight.reversed()
    } else {
        highlight
    }
}

/// The trailing overflow button has a separate hover target.
pub(in crate::app_shell) fn highlight_active_chat(mut line: Line<'static>) -> Line<'static> {
    let title_spans = line.spans.len().saturating_sub(1);
    for span in &mut line.spans[..title_spans] {
        span.style = span.style.patch(row_highlight());
    }
    line
}

pub(super) fn row_line(
    row: &SessionRow,
    harnesses: bool,
    selected: bool,
    movable: bool,
    width: usize,
    unavailable: bool,
    activity: Option<ratatui::text::Span<'static>>,
) -> Line<'static> {
    let marker = if selected { "› " } else { "  " };
    let suffix = if movable { MORE_BUTTON } else { "" };
    let title = if unavailable {
        row.title.clone().fg(palette::warning())
    } else {
        row.title.clone().into()
    };
    let mut spans = vec![marker.fg(palette::focus())];
    // Harness marks appear once Claude Code sessions join the list.
    if harnesses {
        spans.extend([harness_mark(row.harness), " ".into()]);
    }
    spans.push(title);
    let line = dashboard_action_row(Line::from(spans), width, activity, suffix);
    if selected {
        line.set_style(selection_style())
    } else {
        line
    }
}
