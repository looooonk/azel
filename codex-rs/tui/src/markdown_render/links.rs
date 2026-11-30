//! Link labels, destinations, and local file links in rendered markdown.

use super::Writer;
use super::local_links::is_local_path_like_link;
use super::local_links::render_local_link_target;
use super::local_links::source_file_link;
use crate::terminal_hyperlinks::HyperlinkLine;
use crate::terminal_hyperlinks::web_destination;
use crate::width::display_width;
use ratatui::text::Line;
use ratatui::text::Span;

#[derive(Clone, Debug)]
pub(super) struct LinkState {
    pub(super) destination: String,
    pub(super) show_destination: bool,
    pub(super) style_label: bool,
    pub(super) has_visible_label: bool,
    /// Pre-rendered display text for local file links.
    ///
    /// When this is present, label spans are buffered until the link closes so path-like labels
    /// can collapse to this canonical target without losing descriptive labels.
    pub(super) local_target_display: Option<String>,
    pub(super) local_label_spans: Vec<Span<'static>>,
    pub(super) local_label_inline: Vec<Vec<crate::markdown_copy::Inline>>,
}

pub(super) fn should_render_link_destination(dest_url: &str) -> bool {
    !is_local_path_like_link(dest_url)
}

impl<'a, 'policy> Writer<'a, 'policy> {
    pub(super) fn style_link_label(&mut self, mut span: Span<'static>) -> Span<'static> {
        if let Some(link) = self.link.as_mut()
            && web_destination(&link.destination).is_some()
        {
            link.has_visible_label |=
                !span.content.trim().is_empty() && display_width(&span.content) > 0;
            span.style = span.style.patch(self.styles.link);
        }
        span
    }

    pub(super) fn push_link(&mut self, dest_url: String) {
        let style_label = (self.is_hidden_link_destination)(&dest_url);
        if style_label {
            self.push_inline_style(self.styles.link);
        }
        let has_source_location =
            source_file_link(&dest_url).is_some_and(|link| link.location.is_some());
        let show_destination =
            !style_label && should_render_link_destination(&dest_url) && !has_source_location;
        self.link = Some(LinkState {
            show_destination,
            style_label,
            has_visible_label: false,
            local_target_display: if is_local_path_like_link(&dest_url) || has_source_location {
                Some(
                    render_local_link_target(&dest_url, self.cwd.as_deref())
                        .unwrap_or_else(|| dest_url.clone()),
                )
            } else {
                None
            },
            local_label_spans: Vec::new(),
            local_label_inline: Vec::new(),
            destination: dest_url,
        });
    }

    pub(super) fn pop_link(&mut self) {
        if let Some(link) = self.link.take() {
            if link.style_label {
                self.pop_inline_style();
            }
            if link.show_destination
                || (!link.has_visible_label && web_destination(&link.destination).is_some())
            {
                // Link destinations are rendered as " (url)" suffixes. When parsing table cells,
                // append the suffix into the active cell buffer rather than the outer paragraph
                // line to avoid detached url lines.
                if self.in_table_cell() {
                    self.push_span_to_table_cell(" (".into());
                    let mut destination = HyperlinkLine::new(Line::default());
                    destination.push_span(
                        Span::styled(link.destination.clone(), self.styles.link),
                        web_destination(&link.destination).as_deref(),
                    );
                    if let Some(table_state) = self.table_state.as_mut()
                        && let Some(cell) = table_state.current_cell.as_mut()
                    {
                        cell.push_annotated(destination, &self.copy_inline);
                    }
                    self.push_span_to_table_cell(")".into());
                } else {
                    self.push_span(" (".into());
                    let mut destination = HyperlinkLine::new(Line::default());
                    destination.push_span(
                        Span::styled(link.destination.clone(), self.styles.link),
                        web_destination(&link.destination).as_deref(),
                    );
                    self.push_annotated(destination);
                    self.push_span(")".into());
                }
            } else if let Some(local_target_display) = link.local_target_display {
                let source = source_file_link(&link.destination)
                    .filter(|file| file.location.is_some())
                    .map(|_| link.destination.as_str());
                let show_label = link
                    .local_label_spans
                    .iter()
                    .any(|span| !span.content.trim().is_empty());
                let style = self
                    .inline_styles
                    .last()
                    .copied()
                    .unwrap_or_default()
                    .patch(self.styles.code);
                let span = Span::styled(local_target_display, style);
                if self.in_table_cell() {
                    if show_label {
                        for (label_span, inline) in link
                            .local_label_spans
                            .into_iter()
                            .zip(link.local_label_inline)
                        {
                            let previous = std::mem::replace(&mut self.copy_inline, inline);
                            self.push_source_span(label_span, source);
                            self.copy_inline = previous;
                        }
                        self.push_span_to_table_cell(" (".into());
                    }
                    self.copy_inline.push(crate::markdown_copy::Inline::Literal);
                    self.push_source_span(span, source);
                    self.copy_inline.pop();
                    if show_label {
                        self.push_span_to_table_cell(")".into());
                    }
                } else {
                    if self.pending_marker_line {
                        self.push_line(Line::default());
                    }
                    if show_label {
                        for (label_span, inline) in link
                            .local_label_spans
                            .into_iter()
                            .zip(link.local_label_inline)
                        {
                            let previous = std::mem::replace(&mut self.copy_inline, inline);
                            self.push_source_span(label_span, source);
                            self.copy_inline = previous;
                        }
                        self.push_span(" (".into());
                    }
                    self.copy_inline.push(crate::markdown_copy::Inline::Literal);
                    self.push_source_span(span, source);
                    self.copy_inline.pop();
                    if show_label {
                        self.push_span(")".into());
                    }
                    self.line_ends_with_local_link_target = true;
                }
            }
        }
    }

    pub(super) fn push_source_span(&mut self, span: Span<'static>, source: Option<&str>) {
        let mut line = HyperlinkLine::new(Line::from(span));
        if let Some(destination) = source {
            line.hyperlinks
                .push(crate::terminal_hyperlinks::TerminalHyperlink::source(
                    0..line.width(),
                    destination.to_owned(),
                ));
        }
        if let Some(cell) = self
            .table_state
            .as_mut()
            .and_then(|table| table.current_cell.as_mut())
        {
            cell.push_annotated(line, &self.copy_inline);
        } else {
            self.push_annotated(line);
        }
    }

    pub(super) fn collecting_local_link_label(&self) -> bool {
        self.link
            .as_ref()
            .and_then(|link| link.local_target_display.as_ref())
            .is_some()
    }

    pub(super) fn push_local_link_label_span(&mut self, span: Span<'static>) {
        if let Some(link) = self.link.as_mut() {
            link.local_label_spans.push(span);
            link.local_label_inline.push(
                self.copy_inline[..self
                    .copy_inline
                    .len()
                    .min(crate::markdown_copy::MAX_COPY_DEPTH)]
                    .to_vec(),
            );
        }
    }

    pub(super) fn push_local_link_label_break(&mut self) {
        let needs_space = self
            .link
            .as_ref()
            .and_then(|link| link.local_label_spans.last())
            .and_then(|span| span.content.chars().last())
            .is_some_and(|character| !character.is_whitespace());
        if needs_space {
            self.push_local_link_label_span(" ".into());
        }
    }
}
