//! Default and themed styles for rendered markdown.

use super::MarkdownStyles;
use crate::render::highlight::foreground_style_for_scopes_with_theme;
use crate::style::accent_color;
use ratatui::style::Style;

impl Default for MarkdownStyles {
    fn default() -> Self {
        Self::for_theme(&crate::render::highlight::current_syntax_theme())
    }
}

impl MarkdownStyles {
    pub(super) fn for_theme(theme: &syntect::highlighting::Theme) -> Self {
        let foreground = |scopes: &[&str]| {
            let mut style =
                foreground_style_for_scopes_with_theme(theme, scopes).unwrap_or_default();
            style.fg = style.fg.map(|foreground| {
                crate::style::readable_color_on(foreground, /*background*/ None)
            });
            style
        };
        let palette = crate::app_theme::palette();
        Self {
            headings: std::array::from_fn(|index| {
                let color = crate::render::highlight::markdown_heading_color(theme, index + 1)
                    .map(|color| crate::style::readable_color_on(color, Some(palette.base)))
                    .unwrap_or(palette.headings[index]);
                Style::new().fg(color).bold()
            }),
            code: foreground_style_for_scopes_with_theme(
                theme,
                &[
                    "markup.inline.raw.string.markdown",
                    "markup.raw.inline.markdown",
                ],
            )
            .unwrap_or_else(|| Style::new().fg(accent_color())),
            emphasis: foreground(&["markup.italic.markdown"]).italic(),
            strong: foreground(&["markup.bold.markdown"]).bold(),
            strikethrough: Style::new().crossed_out(),
            ordered_list_marker: Style::new()
                .light_blue()
                .patch(foreground(&["markup.list.numbered.markdown"])),
            unordered_list_marker: foreground(&[
                "markup.list.unnumbered.markdown",
                "markup.list.bullet.markdown",
            ]),
            link: Style::new()
                .fg(accent_color())
                .patch(foreground(&["markup.underline.link.markdown"]))
                .underlined(),
            blockquote: Style::new()
                .green()
                .patch(foreground(&["markup.quote.markdown"])),
        }
    }
}

impl MarkdownStyles {
    pub(crate) fn inline_code_color(mut self, color: ratatui::style::Color) -> Self {
        self.code = self.code.fg(color);
        self
    }

    pub(crate) fn ordered_list_marker_color(mut self, color: ratatui::style::Color) -> Self {
        self.ordered_list_marker = self.ordered_list_marker.fg(color);
        self
    }

    pub(crate) fn link_color(mut self, color: ratatui::style::Color) -> Self {
        self.link = self.link.fg(color);
        self
    }

    pub(crate) fn blockquote_color(mut self, color: ratatui::style::Color) -> Self {
        self.blockquote = self.blockquote.fg(color);
        self
    }
}
