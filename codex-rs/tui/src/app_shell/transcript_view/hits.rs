//! Hit testing and text selection over the rendered transcript.

use super::OUTPUT_BLOCK_INDENT;
use super::TranscriptViewport;
use super::transcript_viewport;
use crate::app_shell::ShellState;
use crate::app_shell::TranscriptKind;
use crate::app_shell::text_selection::NormalizedVisualRange;
use crate::app_shell::text_selection::VisualGraphemeHit;
use crate::app_shell::text_selection::grapheme_hit_at;
use crate::app_shell::text_selection::graphemes_in_columns;
use crate::app_shell::text_selection::trim_synthetic_right_padding;
use crate::app_shell::transcript_render::TranscriptLayoutRow;
use crate::app_shell::transcript_render::TranscriptTarget;
use ratatui::layout::Position;
use ratatui::layout::Rect;
use std::ops::Range;
use unicode_width::UnicodeWidthStr;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(in crate::app_shell) enum TranscriptCardHit {
    Review {
        transcript_index: usize,
        review_index: usize,
    },
    ToolGroup {
        transcript_index: usize,
    },
    ToolOutput {
        transcript_index: usize,
    },
    Diff {
        transcript_index: usize,
    },
}

impl TranscriptCardHit {
    pub(super) fn target(self) -> TranscriptTarget {
        match self {
            Self::Review {
                transcript_index,
                review_index,
            } => TranscriptTarget::Review(transcript_index, review_index),
            Self::ToolGroup { transcript_index } => TranscriptTarget::ToolGroup(transcript_index),
            Self::ToolOutput { transcript_index } | Self::Diff { transcript_index } => {
                TranscriptTarget::Item(transcript_index)
            }
        }
    }
}

pub(in crate::app_shell) fn transcript_card_at(
    shell: &ShellState,
    area: Rect,
    position: Position,
) -> Option<TranscriptCardHit> {
    let viewport = transcript_viewport(shell, area);
    transcript_card_hit_at(shell, &viewport, position).map(|(hit, _)| hit)
}

/// Keep the clicked header in place when opening a group adds more than a screen of rows.
pub(in crate::app_shell) fn toggle_tool_group_at(shell: &mut ShellState, area: Rect, index: usize) {
    let before = transcript_viewport(shell, area);
    let target = TranscriptTarget::ToolGroup(index);
    let Some(rows) = before.layout.target_rows(target) else {
        return;
    };
    let offset = rows.start.saturating_sub(before.visible_from);
    shell.toggle_tool_group(index);
    let after = transcript_viewport(shell, area);
    if let Some(rows) = after.layout.target_rows(target) {
        let top = rows.start.saturating_sub(offset);
        shell.transcript_scroll = shell.transcript_scroll_max.get().saturating_sub(top);
        shell.clear_transcript_viewport_anchor();
    }
}

pub(in crate::app_shell) fn transcript_output_at(
    shell: &ShellState,
    area: Rect,
    position: Position,
) -> Option<usize> {
    match transcript_card_at(shell, area, position) {
        Some(TranscriptCardHit::ToolOutput { transcript_index }) => Some(transcript_index),
        Some(
            TranscriptCardHit::Diff { .. }
            | TranscriptCardHit::ToolGroup { .. }
            | TranscriptCardHit::Review { .. },
        )
        | None => None,
    }
}

/// Resolve a terminal position inside the rendered transcript body to its web destination.
pub(in crate::app_shell) fn transcript_hyperlink_at(
    shell: &ShellState,
    area: Rect,
    position: Position,
) -> Option<crate::terminal_hyperlinks::ClickTarget> {
    let viewport = transcript_viewport(shell, area);
    if !viewport.text_body.contains(position) {
        return None;
    }

    let row = viewport
        .visible_from
        .saturating_add(usize::from(position.y.saturating_sub(viewport.text_body.y)));
    let line = viewport.layout.row_at(row)?.line()?;
    let column = usize::from(position.x.saturating_sub(viewport.text_body.x));
    line.hyperlinks
        .iter()
        .find(|hyperlink| hyperlink.columns.contains(&column))
        .and_then(crate::terminal_hyperlinks::TerminalHyperlink::click_target)
}

/// Resolve a terminal position inside the rendered transcript body to its complete grapheme.
pub(in crate::app_shell) fn transcript_text_hit_at(
    shell: &ShellState,
    area: Rect,
    position: Position,
) -> Option<VisualGraphemeHit> {
    let viewport = transcript_viewport(shell, area);
    if !viewport.text_body.contains(position) {
        return None;
    }

    let row = viewport
        .visible_from
        .saturating_add(usize::from(position.y.saturating_sub(viewport.text_body.y)));
    let line = viewport.layout.row_at(row)?.line()?;
    let text = rendered_line_text(line);
    let text = trim_synthetic_right_padding(&text);
    let column = usize::from(position.x.saturating_sub(viewport.text_body.x));
    if let Some(run) = line.math.iter().flat_map(|runs| runs.iter()).find(|run| {
        (usize::from(run.x)..usize::from(run.x + run.formula.columns)).contains(&column)
    }) {
        return Some(VisualGraphemeHit::new(
            row + usize::from(run.formula.above) - usize::from(run.row),
            usize::from(run.x),
            usize::from(run.formula.columns),
        ));
    }
    if column < line.synthetic_prefix_width {
        return None;
    }
    grapheme_hit_at(text, row, column)
}

/// Extract the visible rendered characters covered by a transcript selection.
///
/// The returned text contains rendered labels and Markdown rather than source markup, excludes
/// hyperlink control sequences, and removes alignment prefixes and right-edge card padding before
/// joining logical rows.
pub(in crate::app_shell) fn transcript_selected_text(
    shell: &ShellState,
    area: Rect,
    selection: NormalizedVisualRange,
) -> Option<String> {
    let viewport = transcript_viewport(shell, area);
    if selection.start().row() >= viewport.layout.total_lines
        || selection.end().row() >= viewport.layout.total_lines
    {
        return None;
    }

    let mut selected_rows = Vec::new();
    for row in selection.start().row()..=selection.end().row() {
        let (text, synthetic_prefix_width, math) = match viewport.layout.row_at(row)? {
            TranscriptLayoutRow::Blank => (String::new(), 0, None),
            TranscriptLayoutRow::Rendered(line) => {
                if line.is_math_spacer() {
                    continue;
                }
                (
                    rendered_line_text(line),
                    line.synthetic_prefix_width,
                    line.math.as_deref(),
                )
            }
        };
        let text = trim_synthetic_right_padding(&text);
        let columns =
            selectable_columns_on_row(selection, row, text.width(), synthetic_prefix_width)?;
        let runs = selected_equations(math, &columns);
        selected_rows.push(crate::equations::copy_source(
            graphemes_in_columns(text, columns),
            &runs,
        ));
    }
    Some(selected_rows.join("\n"))
}

pub(super) fn rendered_line_text(line: &crate::terminal_hyperlinks::HyperlinkLine) -> String {
    line.line
        .spans
        .iter()
        .map(|span| span.content.as_ref())
        .collect()
}

pub(super) fn selected_equations<'a>(
    math: Option<&'a [crate::equations::MathRun]>,
    columns: &Range<usize>,
) -> Vec<&'a crate::equations::MathRun> {
    math.into_iter()
        .flatten()
        .filter(|r| {
            r.row == r.formula.above
                && usize::from(r.x) < columns.end
                && usize::from(r.x + r.formula.columns) > columns.start
        })
        .collect()
}

pub(super) fn selectable_columns_on_row(
    selection: NormalizedVisualRange,
    row: usize,
    line_width: usize,
    synthetic_prefix_width: usize,
) -> Option<Range<usize>> {
    let columns = selection.columns_on_row(row, line_width)?;
    let start = columns.start.max(synthetic_prefix_width).min(columns.end);
    Some(start..columns.end)
}

pub(super) fn transcript_card_hit_at(
    shell: &ShellState,
    viewport: &TranscriptViewport,
    position: Position,
) -> Option<(TranscriptCardHit, Range<u16>)> {
    if !viewport.text_body.contains(position) {
        return None;
    }

    let logical_row = viewport
        .visible_from
        .saturating_add(usize::from(position.y.saturating_sub(viewport.text_body.y)));
    let (target, mut indent) = viewport.layout.target_at_row(logical_row)?;
    let hit = match target {
        TranscriptTarget::Review(transcript_index, review_index) => TranscriptCardHit::Review {
            transcript_index,
            review_index,
        },
        TranscriptTarget::ToolGroup(transcript_index) => {
            TranscriptCardHit::ToolGroup { transcript_index }
        }
        TranscriptTarget::Item(transcript_index) => {
            let item = shell.transcript.get(transcript_index)?;
            item.tool_status?;
            match item.kind {
                TranscriptKind::Output => {
                    indent += OUTPUT_BLOCK_INDENT as u16;
                    TranscriptCardHit::ToolOutput { transcript_index }
                }
                TranscriptKind::Diff => TranscriptCardHit::Diff { transcript_index },
                TranscriptKind::System
                | TranscriptKind::User
                | TranscriptKind::Assistant
                | TranscriptKind::Tool
                | TranscriptKind::Separator
                | TranscriptKind::Error => return None,
            }
        }
    };
    let right = if matches!(hit, TranscriptCardHit::Review { .. }) {
        let line = viewport.layout.row_at(logical_row)?.line()?;
        let width = u16::try_from(line.line.width()).unwrap_or(u16::MAX);
        viewport
            .text_body
            .x
            .saturating_add(width)
            .min(viewport.text_body.right())
    } else {
        viewport.text_body.right()
    };
    let columns = viewport.text_body.x.saturating_add(indent)..right;
    columns.contains(&position.x).then_some((hit, columns))
}
