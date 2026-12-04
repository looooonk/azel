//! One layout supplies the painted spans, focus movement, and mouse targets.
use super::Control;
use crate::app_shell::composer_layout::ComposerLayout;
use crate::app_shell::composer_layout::composer_viewport;
use crate::app_shell::composer_render::composer_lines;
use crate::app_shell::composer_render::viewport_cursor_position;
use crate::app_shell::design;
use crate::app_shell::design::palette;
use crate::app_shell::modal_view::render_modal_frame;
use crate::app_shell::project_hub::ProjectHub;
use crate::app_shell::sessions::row_highlight;
use crate::app_theme::project_colors;
use crate::app_theme::project_colors::COLORS;
use crate::line_truncation::truncate_line_with_ellipsis_if_overflow;
use crossterm::event::KeyCode;
use ratatui::buffer::Buffer;
use ratatui::layout::Position;
use ratatui::layout::Rect;
use ratatui::style::Stylize;
use ratatui::text::Line;
use ratatui::text::Span;
use ratatui::widgets::Widget;

struct Hit {
    control: Control,
    line: usize,
    span: usize,
    x: usize,
    width: usize,
}

#[derive(Default)]
pub(super) struct Panel {
    pub(super) frame: Rect,
    body: Rect,
    width: usize,
    lines: Vec<Line<'static>>,
    hits: Vec<Hit>,
    visible: Vec<usize>,
}

impl Panel {
    pub(super) fn new(hub: &ProjectHub, screen: Rect) -> Self {
        let width = usize::from(
            design::pane_content_rect(design::centered_band_rect(screen, 5))
                .width
                .saturating_sub(4),
        );
        let mut p = Self {
            width,
            ..Self::default()
        };
        let Some(settings) = &hub.settings else {
            return p;
        };
        let Some(group) = hub.group(&settings.id) else {
            return p;
        };
        let project = &group.project;
        p.lines.push(Line::from(
            project
                .name
                .clone()
                .fg(project_colors::color(project))
                .bold(),
        ));
        if !settings.confirming {
            p.lines.push(Line::default());
        }
        if let Some(err) = &hub.error {
            p.lines.extend(
                textwrap::wrap(err, width.max(1))
                    .into_iter()
                    .map(|s| Line::from(s.into_owned().fg(palette::error()))),
            );
        }
        let footer = if let Some(editor) = &hub.editor {
            p.lines
                .push(Line::from(editor.label().to_owned().fg(palette::muted())));
            p.lines.extend(
                textwrap::wrap(&format!("{}▏", editor.text), width.max(1))
                    .into_iter()
                    .map(|s| Line::from(s.into_owned())),
            );
            vec![("Save", Control::Save), ("Cancel", Control::Cancel)]
        } else if settings.confirming {
            p.lines.extend(
                textwrap::wrap("Its chats will be ungrouped.", width.max(1))
                    .into_iter()
                    .map(|s| Line::from(s.into_owned())),
            );
            vec![
                ("Cancel", Control::Cancel),
                ("Delete project", Control::Confirm),
            ]
        } else {
            p.lines.push(Line::from(
                "Workspace directories".fg(palette::muted()).bold(),
            ));
            let mut last_host = None;
            for (row, (host, _, path)) in settings.paths().enumerate() {
                if last_host != Some(host) && (host != "local" || settings.roots.len() > 1) {
                    p.lines.push(Line::from(host.clone().fg(palette::muted())));
                }
                last_host = Some(host);
                p.directory(row, &path.to_string_lossy());
            }
            if let Some(edit) = &settings.edit
                && edit.original.is_none()
            {
                if last_host.is_some_and(|host| host != &edit.host) {
                    p.lines
                        .push(Line::from(edit.host.clone().fg(palette::muted())));
                }
                p.directory(edit.row, "");
            }
            p.lines.push(Line::default());
            p.control(0, "+ Add directory".fg(palette::text()), Control::Add);
            p.lines.push(Line::default());
            p.lines
                .push(Line::from("Project color".fg(palette::muted()).bold()));
            p.colors(project_colors::name(project));
            vec![
                ("Rename project", Control::Rename),
                ("Delete project", Control::Delete),
                ("Close", Control::Close),
            ]
        };
        if !settings.confirming {
            p.lines.push(Line::default());
        }
        let footer_start = p.lines.len();
        p.buttons(&footer);
        p.frame = design::centered_band_rect(
            screen,
            u16::try_from(p.lines.len() + 4).unwrap_or(u16::MAX),
        );
        let content = design::pane_content_rect(p.frame);
        let vertical_margin =
            u16::from(!settings.confirming || usize::from(content.height) >= p.lines.len() + 2);
        p.body = content.inner(ratatui::layout::Margin::new(2, vertical_margin));
        let height = usize::from(p.body.height).min(p.lines.len());
        let focus = p
            .hits
            .iter()
            .find(|h| h.control == settings.focus)
            .map_or(0, |h| h.line);
        let footer_height = p.lines.len() - footer_start;
        if height > footer_height + 1 && height < p.lines.len() {
            let slots = height - footer_height - 1;
            let start = focus
                .saturating_sub(slots / 2)
                .clamp(1, footer_start - slots);
            p.visible = std::iter::once(0)
                .chain(start..start + slots)
                .chain(footer_start..p.lines.len())
                .collect();
        } else {
            let start = focus.saturating_sub(height / 2).min(p.lines.len() - height);
            p.visible.extend(start..start + height);
        }
        p
    }

    fn control(&mut self, x: usize, span: Span<'static>, control: Control) {
        let row = self.lines.len() - 1;
        let line = &mut self.lines[row];
        line.push_span(" ".repeat(x.saturating_sub(line.width())));
        self.hits.push(Hit {
            control,
            line: row,
            x,
            width: if matches!(control, Control::Directory(_)) {
                self.width.saturating_sub(2)
            } else {
                span.width()
            },
            span: line.spans.len(),
        });
        line.push_span(span);
    }

    fn directory(&mut self, row: usize, path: &str) {
        let width = self.width.saturating_sub(2);
        let text = truncate_line_with_ellipsis_if_overflow(Line::from(format!("• {path}")), width);
        self.lines.push(Line::default());
        self.control(0, text.to_string().into(), Control::Directory(row));
        self.control(
            self.width.saturating_sub(1),
            "x".fg(palette::muted()),
            Control::Remove(row),
        );
    }

    fn colors(&mut self, active: Option<&str>) {
        const COLS: usize = 5;
        let mut widths = [1; COLS];
        for (i, &(name, ..)) in COLORS.iter().enumerate() {
            widths[i % COLS] = widths[i % COLS].max(2 + name.len());
        }
        let named = widths.iter().sum::<usize>() + COLS - 1 <= self.width;
        if !named {
            widths.fill(1)
        }
        let sum: usize = widths.iter().sum();
        let gap = (self.width.saturating_sub(sum) / (COLS - 1)).min(3);
        let start = self.width.saturating_sub(sum + gap * (COLS - 1)) / 2;
        for (row, colors) in COLORS.chunks(COLS).enumerate() {
            self.lines.push(Line::default());
            let mut x = start;
            for (column, &(name, ..)) in colors.iter().enumerate() {
                let index = row * COLS + column;
                let selected = active == Some(name);
                let mark = if selected { "✓" } else { "●" };
                let text = if named {
                    format!("{mark} {name}")
                } else {
                    mark.to_owned()
                };
                let mut swatch = text.fg(project_colors::swatch(index));
                if selected {
                    swatch = swatch.bold().underlined()
                }
                self.control(x, swatch, Control::Color(index));
                x += widths[column] + gap;
            }
        }
    }

    fn buttons(&mut self, buttons: &[(&'static str, Control)]) {
        let total = buttons.iter().map(|(text, _)| text.len()).sum::<usize>();
        let gap = (self.width.saturating_sub(total) / (buttons.len() - 1)).min(4);
        let stacked = gap == 0;
        let mut x = self.width.saturating_sub(total + gap * (buttons.len() - 1)) / 2;
        for (i, &(text, action)) in buttons.iter().enumerate() {
            if stacked || i == 0 {
                self.lines.push(Line::default());
            }
            if stacked {
                x = self.width.saturating_sub(text.len()) / 2;
            }
            let color = if matches!(action, Control::Delete | Control::Confirm) {
                palette::error()
            } else {
                palette::text()
            };
            self.control(x, text.fg(color), action);
            x += text.len() + gap;
        }
    }

    pub(super) fn at(&self, pos: Position) -> Option<Control> {
        if !self.body.contains(pos) {
            return None;
        }
        let row = *self.visible.get(usize::from(pos.y - self.body.y))?;
        let x = usize::from(pos.x - self.body.x);
        self.hits
            .iter()
            .find(|h| h.line == row && (h.x..h.x + h.width).contains(&x))
            .map(|h| h.control)
    }

    pub(super) fn navigate(&self, focus: Control, key: KeyCode) -> Option<Control> {
        let index = self.hits.iter().position(|h| h.control == focus)?;
        let current = &self.hits[index];
        let n = self.hits.len();
        let index = match key {
            KeyCode::Tab | KeyCode::Right => (index + 1) % n,
            KeyCode::BackTab | KeyCode::Left => (index + n - 1) % n,
            KeyCode::Up | KeyCode::Down => {
                let down = key == KeyCode::Down;
                let row = if down {
                    self.hits
                        .iter()
                        .find(|h| h.line > current.line)
                        .unwrap_or(&self.hits[0])
                        .line
                } else {
                    self.hits
                        .iter()
                        .rev()
                        .find(|h| h.line < current.line)
                        .unwrap_or(&self.hits[n - 1])
                        .line
                };
                return self
                    .hits
                    .iter()
                    .filter(|h| h.line == row)
                    .min_by_key(|h| h.x.abs_diff(current.x))
                    .map(|h| h.control);
            }
            _ => return None,
        };
        Some(self.hits[index].control)
    }

    pub(super) fn field(&self, row: usize) -> Option<Rect> {
        let hit = self
            .hits
            .iter()
            .find(|h| h.control == Control::Directory(row))?;
        let y = self.visible.iter().position(|line| *line == hit.line)?;
        Some(Rect::new(
            self.body.x,
            self.body.y + y as u16,
            hit.width as u16,
            1,
        ))
    }
}

pub(in crate::app_shell) fn render(
    hub: &ProjectHub,
    screen: Rect,
    pointer: Option<Position>,
    buf: &mut Buffer,
) {
    let mut p = Panel::new(hub, screen);
    let Some(settings) = &hub.settings else {
        return;
    };
    settings.area.set(screen);
    let hover = pointer.and_then(|pos| p.at(pos));
    let focus = if hub.editor.is_some() {
        Control::Save
    } else {
        settings.focus
    };
    for hit in &p.hits {
        if settings
            .edit
            .as_ref()
            .is_some_and(|e| hit.control == Control::Directory(e.row))
        {
            continue;
        }
        let span = &mut p.lines[hit.line].spans[hit.span];
        if focus == hit.control {
            *span = span.clone().bold().reversed();
        }
        if hover == Some(hit.control) {
            span.style = span.style.patch(row_highlight());
        }
    }
    render_modal_frame(screen, p.frame, buf);
    for (rect, &i) in p.body.rows().zip(&p.visible) {
        (&p.lines[i]).render(rect, buf);
    }
    if let Some(edit) = &settings.edit
        && let Some(field) = p.field(edit.row)
    {
        let display = edit.editor.display();
        let layout = ComposerLayout::new(display.text(), usize::from(field.width));
        let row = layout.cursor(display.cursor()).line;
        let mut line = composer_lines(
            display.text(),
            false,
            &layout,
            display.selection_range(),
            row..row + 1,
        )
        .pop()
        .unwrap_or_default();
        if !line.spans.is_empty() {
            line.spans.remove(0);
        }
        line.spans.insert(0, "• ".fg(palette::focus()));
        design::fill_rect(buf, field, palette::elevated());
        line.render(field, buf);
    }
}

pub(in crate::app_shell) fn cursor(hub: &ProjectHub, area: Rect) -> Option<Position> {
    let edit = hub.settings.as_ref()?.edit.as_ref()?;
    let field = Panel::new(hub, area).field(edit.row)?;
    let display = edit.editor.display();
    let layout = ComposerLayout::new(display.text(), usize::from(field.width));
    viewport_cursor_position(&composer_viewport(field, layout.cursor(display.cursor()))?)
}
