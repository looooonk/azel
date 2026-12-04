//! Paragraph and prelaid-out row rendering that keeps visible text and links aligned.

use super::HyperlinkLine;
use super::mark_buffer_hyperlinks;
use super::visible_lines_ref;
use crate::render::line_utils::line_to_borrowed;
use ratatui::buffer::Buffer;
use ratatui::buffer::CellWidth;
use ratatui::layout::Rect;
use ratatui::style::Style;
use ratatui::text::Text;
use ratatui::widgets::Paragraph;
use ratatui::widgets::Widget;
use ratatui::widgets::Wrap;

/// Word-wraps without trimming and applies the same vertical scroll to text and links.
pub(crate) struct HyperlinkParagraph<'a> {
    lines: &'a [HyperlinkLine],
    paragraph: Paragraph<'a>,
    scroll_rows: u16,
}

impl<'a> HyperlinkParagraph<'a> {
    pub(crate) fn new(lines: &'a [HyperlinkLine], style: Style) -> Self {
        Self {
            lines,
            paragraph: Paragraph::new(Text::from(visible_lines_ref(lines)))
                .style(style)
                .wrap(Wrap { trim: false }),
            scroll_rows: 0,
        }
    }

    pub(crate) fn scroll(mut self, rows: u16) -> Self {
        self.scroll_rows = rows;
        self
    }
}

impl Widget for HyperlinkParagraph<'_> {
    fn render(self, area: Rect, buf: &mut Buffer) {
        self.paragraph
            .scroll((self.scroll_rows, 0))
            .render(area, buf);
        mark_buffer_hyperlinks(buf, area, self.lines, usize::from(self.scroll_rows));
    }
}

/// Render one already-laid-out row, clipping text and links without wrapping it again.
impl Widget for &HyperlinkLine {
    fn render(self, area: Rect, buf: &mut Buffer) {
        self.line.clone().render(area, buf);
        self.mark_cells(area, buf);
    }
}

impl HyperlinkLine {
    /// Paint a fitted, left-aligned row using the terminal cell widths of its graphemes.
    pub(crate) fn render_fitted(&self, area: Rect, buf: &mut Buffer) {
        Paragraph::new(line_to_borrowed(&self.line)).render(area, buf);
        self.mark_cells(area, buf);
    }

    fn mark_cells(&self, area: Rect, buf: &mut Buffer) {
        if area.is_empty() {
            return;
        }
        for link in &self.hyperlinks {
            let Some(destination) = link.terminal_destination() else {
                continue;
            };
            let mut trailing_columns = 0usize;
            for column in link.columns.start.min(usize::from(area.width))
                ..link.columns.end.min(usize::from(area.width))
            {
                if trailing_columns > 0 {
                    trailing_columns -= 1;
                    continue;
                }
                let cell = &mut buf[(area.x + column as u16, area.y)];
                if cell.diff_option == ratatui::buffer::CellDiffOption::Skip {
                    continue;
                }
                trailing_columns = usize::from(cell.cell_width()).saturating_sub(1);
                let symbol = format!("\x1b]8;;{destination}\x07{}\x1b]8;;\x07", cell.symbol());
                let width = std::num::NonZeroU16::new(cell.cell_width())
                    .unwrap_or(std::num::NonZeroU16::MIN);
                cell.set_symbol(&symbol)
                    .set_diff_option(ratatui::buffer::CellDiffOption::ForcedWidth(width));
            }
        }
    }
}
