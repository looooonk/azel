//! Public entry points that render markdown text into styled lines.

use super::MarkdownStyles;
use super::Writer;
use super::math;
use super::preferences;
use super::source_tables;
use crate::markdown_text_merge::DecodedTextMerge;
use crate::terminal_hyperlinks::HyperlinkLine;
use crate::terminal_hyperlinks::visible_lines;
use pulldown_cmark::Options;
use pulldown_cmark::Parser;
use ratatui::text::Text;
use std::path::Path;

/// Render markdown with default wrapping behavior.
///
/// Use this when the caller does not have a concrete render width yet (for
/// example, snapshot tests or contexts that intentionally defer wrapping). If
/// a viewport width is known, prefer [`render_markdown_text_with_width`] so
/// table fallback and line wrapping decisions match the visible terminal.
pub fn render_markdown_text(input: &str) -> Text<'static> {
    render_markdown_text_with_width(input, /*width*/ None)
}

/// Render markdown constrained to a known terminal width.
///
/// The renderer preserves columnar table structure while values remain
/// scannable and falls back to key/value records when body rows cannot fit
/// readably. Passing `None` keeps intrinsic line widths and disables
/// width-driven wrapping in the markdown writer. Local file links render
/// relative to the current process working directory.
pub(crate) fn render_markdown_text_with_width(input: &str, width: Option<usize>) -> Text<'static> {
    let cwd = std::env::current_dir().ok();
    render_markdown_text_with_width_and_cwd(input, width, cwd.as_deref())
}

/// Render markdown with an explicit working directory for local file links.
///
/// The `cwd` parameter controls how absolute local targets are shortened before display. Passing
/// the session cwd keeps full renders, history cells, and streamed deltas visually aligned even
/// when rendering happens away from the process cwd.
pub(crate) fn render_markdown_text_with_width_and_cwd(
    input: &str,
    width: Option<usize>,
    cwd: Option<&Path>,
) -> Text<'static> {
    Text::from(visible_lines(render_markdown_lines_with_width_and_cwd(
        input, width, cwd,
    )))
}

/// Keep destinations visible by default, including for callers that discard hyperlink metadata.
/// Semantic output paths supply their hidden-destination policy explicitly.
pub(crate) fn render_markdown_lines_with_width_and_cwd(
    input: &str,
    width: Option<usize>,
    cwd: Option<&Path>,
) -> Vec<HyperlinkLine> {
    render_markdown_lines_with_width_cwd_and_hidden_link_destinations(
        input,
        width,
        cwd,
        &never_hide_link_destination,
    )
}

pub(super) fn never_hide_link_destination(_: &str) -> bool {
    false
}

pub(crate) fn render_markdown_lines_with_width_cwd_and_hidden_link_destinations(
    input: &str,
    width: Option<usize>,
    cwd: Option<&Path>,
    is_hidden_link_destination: &dyn Fn(&str) -> bool,
) -> Vec<HyperlinkLine> {
    render_markdown_lines_with_styles_and_policy(
        input,
        width,
        cwd,
        MarkdownStyles::default(),
        is_hidden_link_destination,
    )
}

pub(crate) fn render_markdown_text_with_width_cwd_and_styles(
    input: &str,
    width: Option<usize>,
    cwd: Option<&Path>,
    styles: MarkdownStyles,
) -> Text<'static> {
    Text::from(visible_lines(
        render_markdown_lines_with_width_cwd_and_styles(input, width, cwd, styles),
    ))
}

pub(crate) fn render_markdown_lines_with_width_cwd_and_styles(
    input: &str,
    width: Option<usize>,
    cwd: Option<&Path>,
    styles: MarkdownStyles,
) -> Vec<HyperlinkLine> {
    render_markdown_lines_with_styles_and_policy(
        input,
        width,
        cwd,
        styles,
        &never_hide_link_destination,
    )
}

pub(super) fn render_markdown_lines_with_styles_and_policy(
    input: &str,
    width: Option<usize>,
    cwd: Option<&Path>,
    styles: MarkdownStyles,
    is_hidden_link_destination: &dyn Fn(&str) -> bool,
) -> Vec<HyperlinkLine> {
    let mut options = Options::empty();
    options.insert(Options::ENABLE_STRIKETHROUGH);
    options.insert(Options::ENABLE_TABLES);
    options.set(Options::ENABLE_TASKLISTS, preferences::current().lists);
    let math = math::MathMarkdown::new(input, options, width);
    let parser = DecodedTextMerge::new(source_tables::preserve(
        input,
        math.events(Parser::new_ext(&math.markdown, options).into_offset_iter()),
    ));
    let mut w = Writer::new(input, width, cwd, is_hidden_link_destination);
    w.styles = styles;
    // Drop the consumed parser before the rendering state, including on unwind.
    let mut parser = parser;
    w.run(&mut parser);
    w.text
}
