use std::cell::Cell;
use std::collections::HashSet;

use azel_projects::Project;
use codex_app_server_protocol::Thread;
use codex_protocol::ThreadId;
use ratatui::style::Color;
use ratatui::style::Style;
use ratatui::style::Styled;
use ratatui::style::Stylize;
use ratatui::text::Line;
use ratatui::text::Span;

use super::dashboard::MORE_BUTTON;
use super::dashboard::dashboard_action_row;
use super::dashboard::dashboard_value;
use super::design::palette;
use crate::terminal_palette::best_color;

pub(super) const PAGE_SIZE: u32 = 5;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Direction {
    Previous,
    Next,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(super) struct ProjectChat {
    pub id: ThreadId,
    pub harness: crate::harness::Harness,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Action {
    Toggle(String),
    Details(String),
    New(String),
    Open(String, ThreadId),
    Move(ProjectChat),
    Assign(ProjectChat, Option<String>),
    Page(String, Direction),
    Create(Option<ProjectChat>),
    Rename(String),
    Roots(String),
    Shift(String, azel_projects::OrderChange),
    Delete(String),
    ConfirmDelete(String),
    Import,
    ConfirmImport,
    UseCurrent(String),
    ChooseDirectory(String),
    Back,
}

#[derive(Default)]
pub(super) enum HubView {
    #[default]
    Browse,
    Details(String),
    Move(ProjectChat),
    Delete(String),
    Launch(String),
    Import,
}

pub(super) struct Group {
    pub project: Project,
    pub members: HashSet<ProjectChat>,
    pub unavailable: Vec<String>,
    pub chats: Vec<Chat>,
    pub next: Option<String>,
    pub pages: Vec<Option<String>>,
}

pub(super) struct Chat {
    pub id: ThreadId,
    pub title: String,
    pub cwd: std::path::PathBuf,
    pub external_writer: bool,
    pub harness: crate::harness::Harness,
}

impl Chat {
    pub(super) fn from_thread(thread: Thread) -> Option<Self> {
        Some(Self {
            id: ThreadId::from_string(&thread.id).ok()?,
            external_writer: thread.extra.is_some_and(|extra| extra.external_writer),
            title: thread
                .name
                .filter(|s| !s.trim().is_empty())
                .or_else(|| thread.preview.lines().next().map(str::to_owned))
                .unwrap_or_else(|| "Untitled chat".into()),
            cwd: thread.cwd.to_path_buf(),
            harness: crate::harness::Harness::of_provider(&thread.model_provider),
        })
    }
}

#[derive(Default)]
pub(super) struct ProjectHub {
    pub library: Option<super::project_library::Library>,
    pub editor: Option<super::project_editor::Editor>,
    pub preview_task:
        Option<tokio::task::JoinHandle<color_eyre::Result<super::project_import::Preview>>>,
    pub preview: Option<super::project_import::Preview>,
    pub groups: Vec<Group>,
    pub new_chat: Option<(String, Chat)>,
    pub expanded: HashSet<String>,
    pub failed_resumes: HashSet<ThreadId>,
    pub view: HubView,
    pub selected: Option<usize>,
    pub reveal: Cell<bool>,
    pub error: Option<String>,
    pub width: Cell<usize>,
    pub requested_page: Option<(String, Vec<Option<String>>)>,
    pub load_error: Option<String>,
    pub task: Option<tokio::task::JoinHandle<color_eyre::Result<Vec<Group>>>>,
}

pub(super) struct HubRow {
    pub line: Line<'static>,
    pub action: Option<Action>,
    pub more: Option<Action>,
}

fn project_rgb(rgb: (u8, u8, u8), ansi: Color) -> Color {
    match best_color(rgb) {
        Color::Reset => ansi,
        color => color,
    }
}

fn color(project: &Project) -> Color {
    match project
        .metadata
        .get("appearance.color")
        .or_else(|| project.metadata.get("color"))
        .map(String::as_str)
    {
        Some("red") => Color::LightRed,
        Some("orange") => project_rgb((245, 153, 78), Color::LightRed),
        Some("yellow") => Color::Yellow,
        Some("green") => Color::Green,
        Some("teal" | "cyan") => Color::Cyan,
        Some("blue") => Color::LightBlue,
        Some("purple" | "violet") => project_rgb((180, 142, 240), Color::Magenta),
        Some("pink") => project_rgb((234, 144, 192), Color::LightMagenta),
        Some("gray" | "grey") => Color::Gray,
        Some(value) => match value.parse() {
            Ok(color @ Color::Rgb(r, g, b)) => project_rgb((r, g, b), color),
            Ok(color) => color,
            Err(_) => palette::text(),
        },
        None => palette::text(),
    }
}

impl ProjectHub {
    pub fn group(&self, id: &str) -> Option<&Group> {
        self.groups.iter().find(|group| group.project.id.0 == id)
    }

    pub fn page(&mut self, id: &str, direction: Direction) -> bool {
        let Some(group) = self.group(id) else {
            return false;
        };
        let mut pages = group.pages.clone();
        match direction {
            Direction::Next => {
                let Some(next) = &group.next else {
                    return false;
                };
                pages.push(Some(next.clone()));
            }
            Direction::Previous if pages.len() > 1 => {
                pages.pop();
            }
            Direction::Previous => return false,
        }
        self.requested_page = Some((id.to_owned(), pages));
        true
    }

    pub fn rows(&self, width: usize) -> Vec<HubRow> {
        self.rows_with_session_markers(width, |_| None, |_| None)
    }

    pub fn dashboard_rows(&self, width: usize, shell: &super::ShellState) -> Vec<HubRow> {
        let running: HashSet<_> = std::iter::once(shell)
            .chain(shell.hidden_sessions())
            .filter(|s| s.session_working())
            .map(|s| ProjectChat {
                id: s.thread_id,
                harness: s.harness(),
            })
            .collect();
        let mut busy: HashSet<_> = self
            .groups
            .iter()
            .filter(|g| !g.members.is_disjoint(&running))
            .map(|g| g.project.id.0.as_str())
            .collect();
        if let Some((project, chat)) = &self.new_chat
            && running.contains(&ProjectChat {
                id: chat.id,
                harness: chat.harness,
            })
        {
            busy.insert(project);
        }
        self.rows_with_session_markers(
            width,
            |id| shell.session_marker(id),
            |id| busy.contains(id).then(|| shell.working_spinner()),
        )
    }

    fn rows_with_session_markers(
        &self,
        width: usize,
        session_marker: impl Fn(ThreadId) -> Option<Span<'static>>,
        project_marker: impl Fn(&str) -> Option<Span<'static>>,
    ) -> Vec<HubRow> {
        let mut rows = Vec::new();
        let mut add =
            |title: String, style: Style, action: Option<Action>, more: Option<Action>| {
                let mut line = if let Some(Action::Toggle(id)) = &action {
                    let button_width = Span::raw(MORE_BUTTON).width();
                    let marker = project_marker(id);
                    let available = width.saturating_sub(button_width);
                    let title_width =
                        available.saturating_sub(marker.as_ref().map_or(0, Span::width));
                    let mut line = crate::line_truncation::truncate_line_with_ellipsis_if_overflow(
                        Line::from(title.set_style(style)),
                        title_width,
                    );
                    line.spans.extend(marker);
                    line.push_span(" ".repeat(available.saturating_sub(line.width())));
                    line.push_span(MORE_BUTTON.fg(palette::muted()));
                    line
                } else if more.is_some() {
                    let activity = match &action {
                        Some(Action::Open(_, id)) => session_marker(*id),
                        _ => None,
                    };
                    dashboard_action_row(
                        Line::from(title.set_style(style)),
                        width,
                        activity,
                        MORE_BUTTON,
                    )
                } else {
                    Line::from(dashboard_value(&title, width, 0).set_style(style))
                };
                if self.selected == Some(rows.len()) && action.is_some() {
                    line = line.bg(palette::surface()).bold();
                }
                rows.push(HubRow { line, action, more });
            };
        let muted = Style::new().fg(palette::muted());
        let normal = Style::new().fg(palette::text());
        if let Some(error) = self.error.as_ref().or(self.load_error.as_ref()) {
            for line in textwrap::wrap(error, width.max(1)) {
                add(
                    line.into_owned(),
                    Style::new().fg(palette::error()),
                    None,
                    None,
                );
            }
        }
        if let Some(editor) = &self.editor {
            add(editor.label().into(), muted.bold(), None, None);
            for line in format!("{}▏", editor.text).lines() {
                add(line.into(), normal, None, None);
            }
            add("Enter to save · Esc to cancel".into(), muted, None, None);
            return rows;
        }
        match &self.view {
            HubView::Browse => {
                add("Projects".into(), muted.bold(), None, None);
                for group in &self.groups {
                    let p = &group.project;
                    let expanded = self.expanded.contains(&p.id.0);
                    let arrow = if expanded { "⌄" } else { "›" };
                    add(
                        format!("{arrow} {}", p.name),
                        Style::new().fg(color(p)).bold(),
                        Some(Action::Toggle(p.id.0.clone())),
                        Some(Action::Details(p.id.0.clone())),
                    );
                    if !expanded {
                        continue;
                    }
                    for message in &group.unavailable {
                        add(message.clone(), muted, None, None);
                    }
                    let new_chat = self
                        .new_chat
                        .as_ref()
                        .filter(|(project, chat)| {
                            project == &p.id.0
                                && group.pages.len() <= 1
                                && !group.chats.iter().any(|listed| listed.id == chat.id)
                        })
                        .map(|(_, chat)| chat);
                    for chat in new_chat.into_iter().chain(&group.chats) {
                        add(
                            format!("    {} · {}", chat.harness.label(), chat.title),
                            if chat.external_writer || self.failed_resumes.contains(&chat.id) {
                                normal.fg(palette::warning())
                            } else {
                                normal
                            },
                            Some(Action::Open(p.id.0.clone(), chat.id)),
                            Some(Action::Move(ProjectChat {
                                id: chat.id,
                                harness: chat.harness,
                            })),
                        );
                    }
                    if group.pages.len() > 1 {
                        add(
                            "    ↑ Newer chats".into(),
                            muted,
                            Some(Action::Page(p.id.0.clone(), Direction::Previous)),
                            None,
                        );
                    }
                    if group.next.is_some() {
                        add(
                            "    ↓ Older chats".into(),
                            muted,
                            Some(Action::Page(p.id.0.clone(), Direction::Next)),
                            None,
                        );
                    }
                    add(
                        "    + New chat".into(),
                        muted,
                        Some(Action::New(p.id.0.clone())),
                        None,
                    );
                }
                if self.groups.is_empty() && self.load_error.is_none() {
                    add(
                        if self.task.is_some() {
                            "Loading projects…"
                        } else {
                            "No projects"
                        }
                        .into(),
                        muted,
                        None,
                        None,
                    );
                }
            }
            HubView::Details(id) => {
                add("‹  Projects".into(), muted, Some(Action::Back), None);
                if let Some(group) = self.group(id) {
                    let project = &group.project;
                    add(
                        project.name.clone(),
                        Style::new().fg(color(project)).bold(),
                        None,
                        None,
                    );
                    for (host, paths) in &project.roots {
                        for (index, path) in paths.iter().enumerate() {
                            if index == 0 {
                                let label = if host == "local" {
                                    "Working directory".into()
                                } else {
                                    format!("Working directory · {host}")
                                };
                                add(label, muted, None, None);
                            } else if index == 1 {
                                add("Additional directories".into(), muted, None, None);
                            }
                            for line in textwrap::wrap(&path.display().to_string(), width.max(1)) {
                                add(line.into_owned(), normal, None, None);
                            }
                        }
                    }
                    if project.roots.is_empty() {
                        add(
                            "Uses the chat’s working directory".into(),
                            muted,
                            None,
                            None,
                        );
                    }
                    add(
                        "+ New chat".into(),
                        normal,
                        Some(Action::New(id.clone())),
                        None,
                    );
                }
            }
            HubView::Import => add(
                if self.preview_task.is_some() {
                    "Reading existing projects…"
                } else {
                    "Import existing projects"
                }
                .into(),
                muted.bold(),
                None,
                None,
            ),
            HubView::Delete(_) => add("Delete project?".into(), muted.bold(), None, None),
            HubView::Launch(_) => add(
                "This project's directories belong to another host".into(),
                muted.bold(),
                None,
                None,
            ),
            HubView::Move(thread) => {
                add("‹  Cancel".into(), muted, Some(Action::Back), None);
                add("Move chat to".into(), muted.bold(), None, None);
                add(
                    "No project".into(),
                    normal,
                    Some(Action::Assign(*thread, None)),
                    None,
                );
                for group in &self.groups {
                    add(
                        group.project.name.clone(),
                        Style::new().fg(color(&group.project)),
                        Some(Action::Assign(*thread, Some(group.project.id.0.clone()))),
                        None,
                    );
                }
            }
        }
        if self.library.is_some() {
            use super::project_editor::management_rows;
            for (label, action) in management_rows(self) {
                add(label, normal, Some(action), None);
            }
        }
        rows
    }

    pub fn step(&mut self, direction: Direction) -> bool {
        let rows = self.rows(self.width.get().max(1));
        let selected = (0..rows.len()).filter(|i| rows[*i].action.is_some());
        self.selected = if direction == Direction::Next {
            selected
                .into_iter()
                .find(|i| self.selected.is_none_or(|s| *i > s))
        } else {
            selected
                .into_iter()
                .rev()
                .find(|i| self.selected.is_none_or(|s| *i < s))
        };
        self.reveal.set(true);
        self.selected.is_some()
    }
}
