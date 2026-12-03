//! The project settings dialog owns focus independently of the Sessions sidebar.
use super::ShellState;
use super::backend::AppShellBackend;
use super::design::palette;
use super::modal_view;
use super::modal_view::ModalHit;
use super::project_hub::Action;
use super::project_hub::ProjectHub;
use crate::app_theme::project_colors;
use crate::app_theme::project_colors::COLORS;
use crate::legacy_core::config::Config;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use ratatui::buffer::Buffer;
use ratatui::layout::Position;
use ratatui::layout::Rect;
use ratatui::style::Stylize;
use ratatui::text::Line;
use ratatui::text::Span;
use std::ops::Range;

const COLUMNS: usize = 5;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Control {
    Rename,
    Roots,
    Color(usize),
    NewChat,
    Delete,
    Close,
    Confirm,
    Cancel,
    Save,
}

pub(super) struct Settings {
    pub id: String,
    focus: Control,
    confirming: bool,
}

impl Settings {
    pub fn new(id: String) -> Self {
        Self {
            id,
            focus: Control::Rename,
            confirming: false,
        }
    }

    pub fn confirm_delete(&mut self) {
        self.confirming = true;
        self.focus = Control::Cancel;
    }

    fn navigate(&mut self, key: KeyCode) {
        use Control::*;
        let controls = if self.confirming {
            vec![Cancel, Confirm]
        } else {
            [Rename, Roots]
                .into_iter()
                .chain((0..COLORS.len()).map(Color))
                .chain([NewChat, Delete, Close])
                .collect()
        };
        let index = controls
            .iter()
            .position(|c| *c == self.focus)
            .unwrap_or_default();
        let next = match (key, self.focus) {
            (KeyCode::Up, Color(i)) if i >= COLUMNS => Some(Color(i - COLUMNS)),
            (KeyCode::Up, Color(_)) => Some(Roots),
            (KeyCode::Down, Color(i)) if i + COLUMNS < COLORS.len() => Some(Color(i + COLUMNS)),
            (KeyCode::Down, Color(_)) => Some(NewChat),
            (KeyCode::Tab | KeyCode::Right | KeyCode::Down, _) => {
                Some(controls[(index + 1) % controls.len()])
            }
            (KeyCode::BackTab | KeyCode::Left | KeyCode::Up, _) => {
                Some(controls[(index + controls.len() - 1) % controls.len()])
            }
            _ => None,
        };
        if let Some(next) = next {
            self.focus = next;
        }
    }
}

#[derive(Default)]
struct Panel {
    lines: Vec<Line<'static>>,
    hits: Vec<(usize, Range<usize>, Control)>,
}

impl Panel {
    fn button(&mut self, label: &str, control: Control, focus: Control) {
        let selected = focus == control;
        let mut span =
            label
                .to_owned()
                .fg(if matches!(control, Control::Delete | Control::Confirm) {
                    palette::error()
                } else {
                    palette::text()
                });
        if selected {
            span = span.bold();
        }
        self.hits.push((self.lines.len(), 0..usize::MAX, control));
        self.lines.push(Line::from(vec![
            if selected {
                "> ".fg(palette::focus())
            } else {
                "  ".into()
            },
            span,
        ]));
    }

    fn build(hub: &ProjectHub, width: usize) -> Self {
        use Control::*;
        let mut panel = Self::default();
        let Some(settings) = &hub.settings else {
            return panel;
        };
        let Some(group) = hub.group(&settings.id) else {
            return panel;
        };
        let project = &group.project;
        let focus = settings.focus;
        panel.lines.push(Line::from(
            project
                .name
                .clone()
                .fg(project_colors::color(project))
                .bold(),
        ));
        panel.lines.push(Line::default());
        if let Some(err) = &hub.error {
            panel
                .lines
                .push(Line::from(err.clone().fg(palette::error())));
        }
        if let Some(editor) = &hub.editor {
            panel
                .lines
                .push(Line::from(editor.label().to_owned().fg(palette::muted())));
            for line in format!("{}▏", editor.text).lines() {
                panel.lines.push(Line::from(line.to_owned()));
            }
            panel.lines.push(Line::default());
            panel.button("Save   Enter", Save, Save);
            panel.button("Cancel   Esc", Cancel, Save);
        } else if settings.confirming {
            panel
                .lines
                .push("Delete this project and ungroup its chats?".into());
            panel.lines.push(Line::default());
            panel.button("Cancel", Cancel, focus);
            panel.button("Delete project", Confirm, focus);
        } else {
            panel.button("Rename project", Rename, focus);
            panel.lines.push(Line::default());
            panel.lines.push(Line::from(
                "Workspace directories".fg(palette::muted()).bold(),
            ));
            if project.roots.is_empty() {
                panel
                    .lines
                    .push("  Uses the chat’s working directory".into());
            }
            for (host, paths) in &project.roots {
                if host != "local" {
                    panel
                        .lines
                        .push(Line::from(format!("  {host}").fg(palette::muted())));
                }
                for path in paths {
                    panel.lines.push(format!("  {}", path.display()).into());
                }
            }
            panel.button("Edit directories", Roots, focus);
            panel.lines.push(Line::default());

            let active = project_colors::name(project);
            panel.lines.push(Line::from(vec![
                "Project color".fg(palette::muted()).bold(),
                format!("   {}", active.unwrap_or("default")).fg(project_colors::color(project)),
            ]));
            let cell_width = (width.saturating_sub(2) / COLUMNS).clamp(1, 12);
            for (row, colors) in COLORS.chunks(COLUMNS).enumerate() {
                let focused = matches!(focus, Color(i) if i / COLUMNS == row);
                let mut line = Line::from(if focused {
                    "> ".fg(palette::focus())
                } else {
                    "  ".into()
                });
                for (column, &(name, ..)) in colors.iter().enumerate() {
                    let i = row * COLUMNS + column;
                    let glyph = if active == Some(name) { "◉" } else { "●" };
                    let text = if cell_width >= 10 {
                        format!("{glyph} {name}")
                    } else {
                        glyph.into()
                    };
                    let mut span =
                        Span::from(format!("{text:<cell_width$}")).fg(project_colors::swatch(i));
                    if focus == Color(i) {
                        span = span.reversed().bold();
                    }
                    let start = 2 + column * cell_width;
                    panel
                        .hits
                        .push((panel.lines.len(), start..start + cell_width, Color(i)));
                    line.push_span(span);
                }
                panel.lines.push(line);
            }
            if cell_width < 10
                && let Color(i) = focus
            {
                panel.lines.push(Line::from(
                    format!("  {}", COLORS[i].0).fg(project_colors::swatch(i)),
                ));
            }
            panel.lines.push(Line::default());
            panel.button("New chat", NewChat, focus);
            panel.button("Delete project…", Delete, focus);
            panel.button("Close", Close, focus);
            panel.lines.push(Line::default());
            panel.lines.push(Line::from(
                "Arrows or Tab to navigate · Enter to select · Esc to close".fg(palette::muted()),
            ));
        }
        panel
    }

    fn at(&self, hit: ModalHit) -> Option<Control> {
        self.hits
            .iter()
            .find(|(line, columns, _)| *line == hit.line && columns.contains(&hit.column))
            .map(|(_, _, c)| *c)
    }
}

pub(super) fn render(hub: &ProjectHub, area: Rect, pointer: Option<Position>, buf: &mut Buffer) {
    let mut panel = Panel::build(hub, usize::from(modal_view::modal_body_width(area)));
    if let Some(hit) = pointer.and_then(|p| modal_view::modal_hit(area, p, &panel.lines))
        && let Some(control) = panel.at(hit)
    {
        let line = &mut panel.lines[hit.line];
        let hover = super::sessions::row_highlight();
        match control {
            Control::Color(i) => {
                let span = &mut line.spans[1 + i % COLUMNS];
                span.style = span.style.patch(hover);
            }
            _ => line.style = line.style.patch(hover),
        }
    }
    modal_view::render_modal(area, "Project settings", panel.lines, buf);
}

impl ShellState {
    pub(super) async fn handle_project_settings_key<S: AppShellBackend>(
        &mut self,
        key: KeyEvent,
        config: &Config,
        backend: &mut S,
    ) {
        if self.projects.editor.is_some() {
            self.handle_project_editor(key, config, backend).await;
            return;
        }
        let Some(settings) = &mut self.projects.settings else {
            return;
        };
        let control = match key.code {
            KeyCode::Esc if settings.confirming => Control::Cancel,
            KeyCode::Esc => Control::Close,
            KeyCode::Enter => settings.focus,
            key => {
                settings.navigate(key);
                return;
            }
        };
        self.activate_setting(control, config, backend).await;
    }

    pub(super) async fn click_project_settings<S: AppShellBackend>(
        &mut self,
        area: Rect,
        pos: Position,
        config: &Config,
        backend: &mut S,
    ) {
        let panel = Panel::build(
            &self.projects,
            usize::from(modal_view::modal_body_width(area)),
        );
        let control = if !modal_view::modal_panel_area(area, &panel.lines).contains(pos) {
            Control::Close
        } else if let Some(control) =
            modal_view::modal_hit(area, pos, &panel.lines).and_then(|hit| panel.at(hit))
        {
            control
        } else {
            return;
        };
        self.activate_setting(control, config, backend).await;
    }

    async fn activate_setting<S: AppShellBackend>(
        &mut self,
        control: Control,
        config: &Config,
        backend: &mut S,
    ) {
        let Some(settings) = &mut self.projects.settings else {
            return;
        };
        let id = settings.id.clone();
        let action = match control {
            Control::Close => {
                self.projects.settings = None;
                self.projects.editor = None;
                self.projects.error = None;
                return;
            }
            Control::Cancel => {
                if self.projects.editor.take().is_none() {
                    settings.confirming = false;
                    settings.focus = Control::Delete;
                }
                self.projects.error = None;
                return;
            }
            Control::Save => {
                self.handle_project_editor(KeyEvent::from(KeyCode::Enter), config, backend)
                    .await;
                return;
            }
            Control::Rename => Action::Rename(id),
            Control::Roots => Action::Roots(id),
            Control::Color(i) => Action::SetColor(id, i),
            Control::NewChat => Action::New(id),
            Control::Delete => Action::Delete(id),
            Control::Confirm => Action::ConfirmDelete(id),
        };
        settings.focus = control;
        self.activate_project(action, config, backend).await;
    }

    pub(super) fn scroll_project_settings(&mut self, key: KeyCode) {
        if self.projects.editor.is_none()
            && let Some(settings) = &mut self.projects.settings
        {
            settings.navigate(key);
        }
    }
}
