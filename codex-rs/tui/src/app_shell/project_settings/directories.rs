use super::Control;
use super::DirectoryEdit;
use super::Panel;
use super::Settings;
use super::ShellState;
use crate::app_shell::backend::AppShellBackend;
use crate::app_shell::composer_navigation::ComposerNavigationLayout;
use crate::app_shell::keybindings::ResolvedKey;
use crate::app_shell::keybindings::ShellShortcut;
use crate::app_shell::project_editor::absolute_on_host;
use crate::app_shell::vim_input::VimInputOutcome;
use crate::keymap::KeymapContextSet;
use azel_projects::ProjectId;
use color_eyre::Result;
use color_eyre::eyre::OptionExt;
use color_eyre::eyre::ensure;
use color_eyre::eyre::eyre;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use ratatui::layout::Rect;
use std::path::PathBuf;

impl ShellState {
    pub(super) async fn directory_action<S: AppShellBackend>(
        &mut self,
        control: Control,
        backend: &S,
    ) -> Result<()> {
        let harness = self.harness();
        let settings = self
            .projects
            .settings
            .as_mut()
            .ok_or_eyre("project settings closed")?;
        let row = match control {
            Control::Directory(i) | Control::Remove(i) => i,
            Control::Add => settings.paths().count(),
            _ => unreachable!("directory action"),
        };
        let original = settings
            .paths()
            .nth(row)
            .map(|(host, i, path)| (host.clone(), i, path.clone()));
        if matches!(control, Control::Remove(_)) && original.is_none() {
            settings.edit = None;
            settings.focus = Control::Add;
            return Ok(());
        }
        let (host, original) = if let Some((host, i, path)) = original {
            (host, Some((i, path)))
        } else {
            let lib = self
                .projects
                .library
                .as_ref()
                .ok_or_eyre("project catalog unavailable")?;
            (lib.host(harness)?.to_owned(), None)
        };
        let mut editor = super::ComposerState::default();
        if let Some((_, path)) = &original {
            editor.set_text(path.to_string_lossy());
        }
        settings.edit = Some(DirectoryEdit {
            row,
            host,
            original,
            editor,
        });
        settings.focus = Control::Directory(row);
        if matches!(control, Control::Remove(_)) {
            self.write_directory(None, backend).await?;
        }
        Ok(())
    }

    pub(in crate::app_shell) fn directory_field(&self, area: Rect) -> Option<Rect> {
        let row = self.projects.settings.as_ref()?.edit.as_ref()?.row;
        Panel::new(&self.projects, area).field(row)
    }

    pub(super) async fn edit_directory_key<S: AppShellBackend>(
        &mut self,
        key: KeyEvent,
        backend: &S,
    ) {
        let key = match self
            .keybindings
            .resolve(key, KeymapContextSet::answer_editor())
        {
            ResolvedKey::Key(key) | ResolvedKey::Navigation(key) => key,
            ResolvedKey::Shortcut(ShellShortcut::ExternalEditor) => {
                self.request_external_editor();
                return;
            }
            _ => return,
        };
        let ctrl = key.modifiers == KeyModifiers::CONTROL;
        if key.code == KeyCode::Enter
            || matches!(
                key.code,
                KeyCode::Char('\n' | '\r' | '\u{2028}' | '\u{2029}')
            )
            || ctrl && matches!(key.code, KeyCode::Char('j' | 'm'))
        {
            self.finish_directory(backend).await;
            return;
        }
        if self.handle_text_copy_shortcut_with(key, crate::clipboard_copy::copy_to_clipboard) {
            return;
        }
        if ctrl && key.code == KeyCode::Char('o') && self.keybindings.configured("global", "copy") {
            self.copy_text_selection_with(crate::clipboard_copy::copy_to_clipboard);
            return;
        }
        if ctrl
            && key.code == KeyCode::Char('g')
            && !self
                .keybindings
                .configured("global", "open_external_editor")
        {
            self.request_external_editor();
            return;
        }
        let Some(settings) = &self.projects.settings else {
            return;
        };
        let layout = ComposerNavigationLayout::Area(settings.area.get());
        if key.modifiers.contains(KeyModifiers::SHIFT)
            && self.extend_composer_selection(key, layout)
        {
            return;
        }
        let Some(settings) = &mut self.projects.settings else {
            return;
        };
        let Some(edit) = &mut settings.edit else {
            return;
        };
        self.projects.error = None;
        match key.code {
            KeyCode::Up => self.move_composer_up(layout),
            KeyCode::Down => self.move_composer_down(layout),
            KeyCode::Esc if edit.editor.selected_text().is_some() => edit.editor.clear_selection(),
            KeyCode::Esc => {
                if edit.original.is_none() {
                    settings.focus = Control::Add;
                }
                settings.edit = None;
            }
            KeyCode::Tab | KeyCode::BackTab => {
                edit.editor.insert_str("    ");
            }
            _ => {
                if let Some(result) = edit.editor.edit_key(key) {
                    self.report_composer_insert(result);
                }
            }
        }
    }

    pub(in crate::app_shell) async fn paste_directory<S: AppShellBackend>(
        &mut self,
        text: &str,
        backend: &S,
    ) {
        let (line, finish) = text
            .split_once(['\r', '\n', '\u{2028}', '\u{2029}'])
            .map_or((text, false), |(line, _)| (line, true));
        let editor = self.focused_editor_mut();
        if !line.is_empty() {
            let result = editor.insert_str(line);
            if result != crate::app_shell::composer::ComposerInsertResult::Inserted {
                self.report_composer_insert(result);
                return;
            }
        }
        if finish {
            self.finish_directory(backend).await;
        }
    }

    pub(in crate::app_shell) async fn complete_directory_editor<S: AppShellBackend>(
        &mut self,
        result: Result<VimInputOutcome>,
        backend: &S,
    ) {
        let Some(editor) = self
            .projects
            .settings
            .as_mut()
            .and_then(Settings::editor_mut)
        else {
            return;
        };
        match result {
            Ok(VimInputOutcome::Submit(text)) => {
                editor.clear_text();
                self.paste_directory(&format!("{text}\n"), backend).await;
            }
            Ok(VimInputOutcome::ReturnDraft(text)) => {
                editor.clear_text();
                self.paste_directory(&text, backend).await;
            }
            Ok(VimInputOutcome::Cancelled) => {}
            Err(err) => self.projects.error = Some(err.to_string()),
        }
    }

    pub(super) async fn finish_directory<S: AppShellBackend>(&mut self, backend: &S) -> bool {
        let Some(settings) = &mut self.projects.settings else {
            return false;
        };
        let Some(edit) = &settings.edit else {
            return false;
        };
        if edit.original.is_none() && edit.editor.text().is_empty() {
            settings.edit = None;
            settings.focus = Control::Add;
            self.projects.error = None;
            return true;
        }
        let path = PathBuf::from(edit.editor.text());
        match self.write_directory(Some(path), backend).await {
            Ok(()) => true,
            Err(error) => {
                self.projects.error = Some(error.to_string());
                false
            }
        }
    }

    async fn write_directory<S: AppShellBackend>(
        &mut self,
        replacement: Option<PathBuf>,
        backend: &S,
    ) -> Result<()> {
        let lib = self
            .projects
            .library
            .as_ref()
            .ok_or_eyre("project catalog unavailable")?;
        let settings = self
            .projects
            .settings
            .as_mut()
            .ok_or_eyre("project settings closed")?;
        let edit = settings
            .edit
            .as_ref()
            .ok_or_eyre("no directory is being edited")?;
        if let Some(path) = &replacement {
            ensure!(
                absolute_on_host(path, &edit.host),
                "Enter an absolute directory path."
            );
        }
        let original = edit.original.as_ref().map(|(i, path)| (*i, path.as_path()));
        let paths = lib
            .db
            .edit_root(
                &ProjectId(settings.id.clone()),
                &edit.host,
                original,
                replacement.as_deref(),
            )
            .await
            .map_err(|e| eyre!("{e:#}"))?;
        let index = original
            .map(|(i, _)| i)
            .unwrap_or_else(|| paths.len().saturating_sub(1));
        let host = edit.host.clone();
        if paths.is_empty() {
            settings.roots.remove(&host);
        } else {
            settings.roots.insert(host.clone(), paths.clone());
        }
        settings.edit = None;
        let row = settings
            .paths()
            .position(|(h, i, _)| h == &host && i == index);
        settings.focus = row.map_or(Control::Add, Control::Directory);
        if let Some(group) = self
            .projects
            .groups
            .iter_mut()
            .find(|g| g.project.id.0 == settings.id)
        {
            if paths.is_empty() {
                group.project.roots.remove(&host);
            } else {
                group.project.roots.insert(host, paths);
            }
        }
        self.projects.error = None;
        self.refresh_projects(backend);
        Ok(())
    }
}
