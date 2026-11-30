//! Building styled output lines, prefixes, and inline style stacks.

use super::Writer;
use super::web_links::style_bare_web_urls;
use crate::terminal_hyperlinks::HyperlinkLine;
use crate::terminal_hyperlinks::web_destination;
use crate::wrapping::RtOptions;
use ratatui::style::Style;
use ratatui::text::Line;
use ratatui::text::Span;

impl<'a, 'policy> Writer<'a, 'policy> {
    pub(super) fn push_inline_style(&mut self, style: Style) {
        let current = self.inline_styles.last().copied().unwrap_or_default();
        let merged = current.patch(style);
        self.inline_styles.push(merged);
    }

    pub(super) fn pop_inline_style(&mut self) {
        self.inline_styles.pop();
    }

    pub(super) fn flush_current_line(&mut self) {
        if let Some(mut line) = self.current_line_content.take() {
            if let Some(level) = self.active_heading {
                let heading_style = self.styles.headings[level as usize - 1];
                for span in &mut line.line.spans {
                    span.style = span.style.patch(heading_style);
                }
            }
            let style = self.current_line_style;
            let mut source = crate::terminal_hyperlinks::LogicalLineSource::from_line(&line.line);
            source.copy = Some(std::sync::Arc::new(std::mem::take(&mut self.copy_line)));
            // NB we don't wrap code in code blocks, in order to preserve whitespace for copy/paste.
            if !self.current_line_in_code_block
                && let Some(width) = self.wrap_width
            {
                line.source = Some(source);
                let opts = RtOptions::new(width)
                    .initial_indent(self.current_initial_indent.clone().into())
                    .subsequent_indent(self.current_subsequent_indent.clone().into());
                for wrapped in crate::terminal_hyperlinks::adaptive_wrap_hyperlink_lines(
                    std::slice::from_ref(&line),
                    opts,
                ) {
                    self.push_output_line(wrapped.style(style));
                }
            } else {
                let mut spans = self.current_initial_indent.clone();
                source.prefix_bytes = spans.iter().map(|span| span.content.len()).sum();
                source.continuation_indent = self.current_subsequent_indent.clone().into();
                line.source = Some(source);
                let shift = Self::spans_display_width(&spans);
                spans.append(&mut line.line.spans);
                for hyperlink in &mut line.hyperlinks {
                    hyperlink.columns =
                        hyperlink.columns.start + shift..hyperlink.columns.end + shift;
                }
                line.line = Line::from_iter(spans);
                self.push_output_line(line.style(style));
            }
            self.current_initial_indent.clear();
            self.current_subsequent_indent.clear();
            self.current_line_in_code_block = false;
            self.line_ends_with_local_link_target = false;
        }
    }

    /// Push a line that has already been laid out at the correct width, skipping
    /// word wrapping.
    ///
    /// Table lines are pre-formatted with exact column widths and separators.
    /// Passing them through `word_wrap_line` would break the layout at
    /// arbitrary positions. This method prepends the indent/blockquote prefix
    /// and pushes directly to `self.text`.
    pub(super) fn is_blockquote_active(&self) -> bool {
        self.indent_stack
            .iter()
            .any(|ctx| ctx.prefix.iter().any(|p| p.content.contains('>')))
    }

    pub(super) fn push_prewrapped_line(
        &mut self,
        mut line: HyperlinkLine,
        pending_marker_line: bool,
    ) {
        self.flush_current_line();
        let blockquote_active = self.is_blockquote_active();
        let style = if blockquote_active {
            self.styles.blockquote.patch(line.line.style)
        } else {
            line.line.style
        };

        let mut spans = self.prefix_spans(pending_marker_line);
        let mut source = crate::terminal_hyperlinks::LogicalLineSource::from_line(&line.line);
        let mut copy = line
            .source
            .as_ref()
            .and_then(|source| source.copy.as_deref())
            .cloned()
            .unwrap_or_default();
        copy.code_source = self.transformed_code_source.clone();
        copy.quote_source = self.quote_sources.first().cloned();
        copy.prefix = self.copy_prefix(pending_marker_line);
        copy.continuation = self.copy_prefix(/*pending_marker_line*/ false);
        copy.item_prefix = self.copy_prefix(/*pending_marker_line*/ true);
        source.copy = Some(std::sync::Arc::new(copy));
        source.prefix_bytes = spans.iter().map(|span| span.content.len()).sum();
        source.continuation_indent = self.prefix_spans(/*pending_marker_line*/ false).into();
        line.source = Some(source);
        let shift = Self::spans_display_width(&spans);
        spans.append(&mut line.line.spans);
        for hyperlink in &mut line.hyperlinks {
            hyperlink.columns = hyperlink.columns.start + shift..hyperlink.columns.end + shift;
        }
        line.line = Line::from(spans);
        self.push_output_line(line.style(style));
    }

    pub(super) fn push_line(&mut self, line: Line<'static>) {
        self.flush_current_line();
        let blockquote_active = self.is_blockquote_active();
        let style = if blockquote_active {
            self.styles.blockquote
        } else {
            line.style
        };
        let was_pending = self.pending_marker_line;

        self.current_initial_indent = self.prefix_spans(was_pending);
        self.current_subsequent_indent = self.prefix_spans(/*pending_marker_line*/ false);
        self.current_line_style = style;
        self.copy_line = crate::markdown_copy::CopyLine::default();
        self.copy_line.prefix = self.copy_prefix(was_pending);
        self.copy_line.continuation = self.copy_prefix(/*pending_marker_line*/ false);
        self.copy_line.item_prefix = self.copy_prefix(/*pending_marker_line*/ true);
        self.copy_line.code = self.in_code_block;
        self.copy_line.code_source = self.transformed_code_source.clone();
        self.copy_line.quote_source = self.quote_sources.first().cloned();
        self.copy_line
            .push(line.spans.iter().map(|span| span.content.len()).sum(), &[]);
        self.current_line_content = Some(HyperlinkLine::new(line));
        self.current_line_in_code_block = self.in_code_block;
        self.line_ends_with_local_link_target = false;

        self.pending_marker_line = false;
    }

    pub(super) fn push_hyperlink_line(&mut self, line: HyperlinkLine) {
        let hyperlinks = line.hyperlinks;
        self.push_line(line.line);
        if let Some(current) = self.current_line_content.as_mut() {
            current.hyperlinks = hyperlinks;
        }
    }

    pub(super) fn push_span(&mut self, span: Span<'static>) {
        let span = self.style_link_label(span);
        if self.current_line_content.is_none() {
            self.push_line(Line::default());
        }
        if let Some(line) = self.current_line_content.as_mut() {
            self.copy_line.push(span.content.len(), &self.copy_inline);
            line.push_span(
                span,
                self.link.as_ref().map(|link| link.destination.as_str()),
            );
        }
    }

    pub(super) fn push_annotated(&mut self, mut appended: HyperlinkLine) {
        if self.current_line_content.is_none() {
            self.push_line(Line::default());
        }
        if let Some(line) = self.current_line_content.as_mut() {
            self.copy_line.push(
                appended
                    .line
                    .spans
                    .iter()
                    .map(|span| span.content.len())
                    .sum(),
                &self.copy_inline,
            );
            let shift = line.width();
            line.line.spans.append(&mut appended.line.spans);
            line.hyperlinks
                .extend(appended.hyperlinks.into_iter().map(|mut link| {
                    link.columns = link.columns.start + shift..link.columns.end + shift;
                    link
                }));
        }
    }

    pub(super) fn push_text_spans(&mut self, text: &str, style: Style) {
        let span = self.style_link_label(Span::styled(text.to_string(), style));
        let destination = self
            .link
            .as_ref()
            .and_then(|link| web_destination(&link.destination));
        let annotated = if let Some(destination) = destination {
            let mut annotated = HyperlinkLine::new(Line::default());
            annotated.push_span(span, Some(&destination));
            annotated
        } else if self.link.is_some() || self.in_code_block {
            HyperlinkLine::new(Line::from(span))
        } else {
            style_bare_web_urls(span, self.styles.link)
        };
        self.push_annotated(annotated);
    }

    pub(super) fn push_blank_line(&mut self) {
        self.flush_current_line();
        if self.indent_stack.iter().all(|ctx| ctx.is_list) {
            self.push_output_line(HyperlinkLine::new(Line::default()));
        } else {
            self.push_line(Line::default());
            self.flush_current_line();
        }
    }

    pub(super) fn push_output_line(&mut self, line: HyperlinkLine) {
        self.text.push(line);
    }

    pub(super) fn copy_prefix(&self, pending_marker_line: bool) -> String {
        // Code's display padding is not a Markdown container. Keep only the innermost semantic
        // containers so lazy continuation lines cannot each retain an arbitrarily deep prefix.
        let containers =
            &self.indent_stack[..self.indent_stack.len() - usize::from(self.in_code_block)];
        let containers = &containers[containers
            .len()
            .saturating_sub(crate::markdown_copy::MAX_COPY_DEPTH)..];
        let last_list = containers.iter().rposition(|context| context.is_list);
        let mut prefix = String::new();
        for (index, context) in containers.iter().enumerate() {
            if context.is_list {
                let marker = &context.copy_marker;
                let width = marker.find('[').unwrap_or(marker.len());
                if pending_marker_line && Some(index) == last_list {
                    prefix.push_str(marker);
                } else {
                    prefix.extend(std::iter::repeat_n(' ', width));
                }
            } else {
                prefix.extend(context.prefix.iter().map(|span| span.content.as_ref()));
            }
        }
        prefix
    }

    pub(super) fn prefix_spans(&self, pending_marker_line: bool) -> Vec<Span<'static>> {
        let mut prefix: Vec<Span<'static>> = Vec::new();
        let last_marker_index = if pending_marker_line {
            self.indent_stack
                .iter()
                .enumerate()
                .rev()
                .find_map(|(i, ctx)| if ctx.marker.is_some() { Some(i) } else { None })
        } else {
            None
        };
        let last_list_index = self.indent_stack.iter().rposition(|ctx| ctx.is_list);

        for (i, ctx) in self.indent_stack.iter().enumerate() {
            if pending_marker_line {
                if Some(i) == last_marker_index
                    && let Some(marker) = &ctx.marker
                {
                    prefix.extend(marker.iter().cloned());
                    continue;
                }
                if ctx.is_list && last_marker_index.is_some_and(|idx| idx > i) {
                    continue;
                }
            } else if ctx.is_list && Some(i) != last_list_index {
                continue;
            }
            prefix.extend(ctx.prefix.iter().cloned());
        }

        prefix
    }
}
