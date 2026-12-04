//! Focus and actions for the project settings dialog.
use super::ShellState;
use super::backend::AppShellBackend;
use super::composer::ComposerState;
use super::project_hub::Action;
use crate::legacy_core::config::Config;
use azel_projects::Project;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use ratatui::layout::Position;
use ratatui::layout::Rect;
use std::cell::Cell;
use std::collections::BTreeMap;
use std::path::PathBuf;

mod directories;
mod panel;
use panel::Panel;
pub(super) use panel::cursor;
pub(super) use panel::render;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Control {
    Directory(usize),
    Remove(usize),
    Add,
    Color(usize),
    Rename,
    Delete,
    Close,
    Confirm,
    Cancel,
    Save,
}

struct DirectoryEdit {
    row: usize,
    host: String,
    original: Option<(usize, PathBuf)>,
    editor: ComposerState,
}

pub(super) struct Settings {
    pub id: String,
    area: Cell<Rect>,
    focus: Control,
    confirming: bool,
    roots: BTreeMap<String, Vec<PathBuf>>,
    edit: Option<DirectoryEdit>,
}

impl Settings {
    pub fn new(project: &Project) -> Self {
        Self {
            id: project.id.0.clone(),
            area: Cell::new(Rect::new(0, 0, 80, 24)),
            focus: if project.roots.values().all(Vec::is_empty) {
                Control::Add
            } else {
                Control::Directory(0)
            },
            roots: project.roots.clone(),
            confirming: false,
            edit: None,
        }
    }

    pub fn confirm_delete(&mut self) {
        self.confirming = true;
        self.focus = Control::Cancel;
    }

    pub(super) fn editor(&self) -> Option<&ComposerState> {
        self.edit.as_ref().map(|edit| &edit.editor)
    }

    pub(super) fn editor_mut(&mut self) -> Option<&mut ComposerState> {
        self.edit.as_mut().map(|edit| &mut edit.editor)
    }

    fn paths(&self) -> impl Iterator<Item = (&String, usize, &PathBuf)> {
        self.roots.iter().flat_map(|(host, paths)| {
            paths
                .iter()
                .enumerate()
                .map(move |(i, path)| (host, i, path))
        })
    }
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
        let Some(settings) = &self.projects.settings else {
            return;
        };
        if settings.edit.is_some() {
            self.edit_directory_key(key, backend).await;
            return;
        }
        let control = match key.code {
            KeyCode::Esc if settings.confirming => Control::Cancel,
            KeyCode::Esc => Control::Close,
            KeyCode::Enter => settings.focus,
            key => {
                self.scroll_project_settings(key);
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
        let panel = Panel::new(&self.projects, area);
        let mut control = if !panel.frame.contains(pos) {
            Control::Close
        } else if let Some(control) = panel.at(pos) {
            control
        } else {
            return;
        };
        let Some(settings) = &self.projects.settings else {
            return;
        };
        if let Some(edit) = &settings.edit {
            if control == Control::Directory(edit.row) {
                return;
            }
            if control != Control::Remove(edit.row) {
                // Saving a new path can insert it before the clicked row in host order.
                let target = match control {
                    Control::Directory(i) | Control::Remove(i) => settings
                        .paths()
                        .nth(i)
                        .map(|(host, index, path)| (host.clone(), index, path.clone())),
                    _ => None,
                };
                if !self.finish_directory(backend).await {
                    return;
                }
                if let Some((host, index, path)) = target {
                    let next =
                        self.projects.settings.as_ref().and_then(|s| {
                            s.paths().position(|entry| entry == (&host, index, &path))
                        });
                    let Some(row) = next else { return };
                    control = if matches!(control, Control::Remove(_)) {
                        Control::Remove(row)
                    } else {
                        Control::Directory(row)
                    };
                }
            }
        }
        self.activate_setting(control, config, backend).await;
        if matches!(control, Control::Directory(_))
            && let Some(editor) = self
                .projects
                .settings
                .as_mut()
                .and_then(Settings::editor_mut)
        {
            // A click in an inactive, truncated path refers to its visible beginning.
            editor.set_cursor(0);
        }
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
        settings.focus = control;
        self.projects.error = None;
        let action = match control {
            Control::Close => {
                self.projects.settings = None;
                self.projects.editor = None;
                return;
            }
            Control::Cancel => {
                if self.projects.editor.take().is_some() {
                    settings.focus = Control::Rename;
                } else {
                    settings.confirming = false;
                    settings.focus = Control::Delete;
                }
                return;
            }
            Control::Save => {
                settings.focus = Control::Rename;
                self.handle_project_editor(KeyEvent::from(KeyCode::Enter), config, backend)
                    .await;
                return;
            }
            Control::Add | Control::Directory(_) | Control::Remove(_) => {
                if let Err(error) = self.directory_action(control, backend).await {
                    self.projects.error = Some(error.to_string());
                }
                return;
            }
            Control::Rename => Action::Rename(id),
            Control::Color(i) => Action::SetColor(id, i),
            Control::Delete => Action::Delete(id),
            Control::Confirm => Action::ConfirmDelete(id),
        };
        self.activate_project(action, config, backend).await;
    }

    pub(super) fn scroll_project_settings(&mut self, key: KeyCode) {
        if self.projects.editor.is_some() {
            return;
        }
        let Some(settings) = &self.projects.settings else {
            return;
        };
        if settings.edit.is_some() {
            return;
        }
        // Navigation uses the same control order and columns as the rendered dialog.
        let panel = Panel::new(&self.projects, settings.area.get());
        if let Some(control) = panel.navigate(settings.focus, key)
            && let Some(settings) = &mut self.projects.settings
        {
            settings.focus = control;
        }
    }
}
