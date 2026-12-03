use super::ShellState;
use super::backend::AppShellBackend;
use super::project_hub::Action;
use super::project_hub::HubView;
use super::project_hub::ProjectHub;
use crate::harness::Harness;
use crate::legacy_core::config::Config;
use azel_projects::ProjectId;
use codex_protocol::ThreadId;
use color_eyre::Result;
use color_eyre::eyre::ensure;
use color_eyre::eyre::eyre;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use std::path::Path;
use std::path::PathBuf;

fn absolute_on_host(path: &Path, host: &str) -> bool {
    if host == "local" {
        path.is_absolute()
    } else {
        codex_utils_path_uri::LegacyAppPathString::from_path(path)
            .to_inferred_path_uri()
            .is_some()
    }
}

pub(super) struct Editor {
    pub action: Action,
    pub text: String,
}
impl Editor {
    pub fn label(&self) -> &str {
        match self.action {
            Action::Roots(_) => "Workspace directories · Tab separates paths · clear to remove",
            Action::ChooseDirectory(_) => "Directory for this chat",
            Action::Rename(_) => "Rename project",
            _ => "New project name",
        }
    }
}

pub(super) fn management_rows(hub: &ProjectHub) -> Vec<(String, Action)> {
    match &hub.view {
        HubView::Browse => vec![
            ("+ New project".into(), Action::Create(None)),
            ("Import existing projects…".into(), Action::Import),
        ],
        HubView::Move(thread) => vec![("+ New project".into(), Action::Create(Some(*thread)))],
        HubView::Details(id) => vec![
            ("Rename project".into(), Action::Rename(id.clone())),
            (
                "Edit workspace directories".into(),
                Action::Roots(id.clone()),
            ),
            (
                "Move project up".into(),
                Action::Shift(id.clone(), azel_projects::OrderChange::Earlier),
            ),
            (
                "Move project down".into(),
                Action::Shift(id.clone(), azel_projects::OrderChange::Later),
            ),
            ("Delete project…".into(), Action::Delete(id.clone())),
        ],
        HubView::Delete(id) => vec![
            (
                "Delete project and ungroup its chats".into(),
                Action::ConfirmDelete(id.clone()),
            ),
            ("Cancel".into(), Action::Back),
        ],
        HubView::Import => {
            if let Some(p) = &hub.preview {
                let sessions: usize = p.projects.iter().map(|p| p.members.len()).sum();
                vec![
                    (
                        format!(
                            "Import {} projects · {sessions} assignments · {} unresolved",
                            p.projects.len(),
                            p.unresolved
                        ),
                        Action::ConfirmImport,
                    ),
                    ("Cancel".into(), Action::Back),
                ]
            } else {
                vec![("Cancel".into(), Action::Back)]
            }
        }
        HubView::Launch(id) => vec![
            (
                "Use current workspace for this chat".into(),
                Action::UseCurrent(id.clone()),
            ),
            (
                "Choose a directory for this chat".into(),
                Action::ChooseDirectory(id.clone()),
            ),
            ("Cancel".into(), Action::Back),
        ],
    }
}

impl ShellState {
    pub(super) fn project_chat(&self, id: ThreadId) -> super::project_hub::ProjectChat {
        let harness = if id == self.thread_id {
            self.harness()
        } else {
            self.session_list
                .harness_for_thread(id)
                .or_else(|| {
                    self.projects
                        .groups
                        .iter()
                        .flat_map(|g| &g.chats)
                        .find(|c| c.id == id)
                        .map(|c| c.harness)
                })
                .unwrap_or_default()
        };
        super::project_hub::ProjectChat { id, harness }
    }

    pub(super) async fn manage_project<S: AppShellBackend>(
        &mut self,
        action: Action,
        config: &Config,
        backend: &mut S,
    ) -> Result<()> {
        let lib = self
            .projects
            .library
            .clone()
            .ok_or_else(|| eyre!("project catalog unavailable"))?;
        match action {
            Action::Create(_)
            | Action::Rename(_)
            | Action::Roots(_)
            | Action::ChooseDirectory(_) => {
                let text = match &action {
                    Action::Rename(id) => self
                        .projects
                        .group(id)
                        .map(|g| g.project.name.clone())
                        .unwrap_or_default(),
                    Action::Roots(id) => self
                        .projects
                        .group(id)
                        .and_then(|g| g.project.roots.get(lib.host(self.harness()).ok()?))
                        .map(|paths| {
                            paths
                                .iter()
                                .map(|p| p.display().to_string())
                                .collect::<Vec<_>>()
                                .join("\n")
                        })
                        .unwrap_or_default(),
                    _ => String::new(),
                };
                self.projects.editor = Some(Editor { action, text });
            }
            Action::Shift(id, change) => {
                lib.db
                    .shift(&ProjectId(id), change)
                    .await
                    .map_err(|e| eyre!("{e:#}"))?;
                self.refresh_projects(backend);
            }
            Action::Delete(id) => self.project_menu(HubView::Delete(id)),
            Action::ConfirmDelete(id) => {
                lib.db
                    .delete(&ProjectId(id))
                    .await
                    .map_err(|e| eyre!("{e:#}"))?;
                self.project_menu(HubView::Browse);
                self.start_session_list_refresh(backend);
            }
            Action::Import => {
                let handle = backend
                    .app_server_request_handle()
                    .ok_or_else(|| eyre!("Codex project source is unavailable"))?;
                let params = self.session_list.list_params_with_cursor(None);
                let claude =
                    backend
                        .claude_host()
                        .map(|host| super::project_catalog::ClaudeChats {
                            host,
                            fallback_cwd: config.cwd.clone(),
                        });
                if let Some(task) = self.projects.preview_task.take() {
                    task.abort();
                }
                self.projects.preview = None;
                self.project_menu(HubView::Import);
                self.projects.preview_task = Some(tokio::spawn(async move {
                    super::project_import::preview(&lib, handle, params, claude).await
                }));
            }
            Action::ConfirmImport => {
                let preview = self
                    .projects
                    .preview
                    .as_ref()
                    .ok_or_else(|| eyre!("import preview unavailable"))?;
                let count = lib
                    .db
                    .import(
                        lib.source(Harness::Codex)?,
                        lib.host(Harness::Codex)?,
                        &preview.projects,
                    )
                    .await
                    .map_err(|e| eyre!("{e:#}"))?;
                self.projects.preview = None;
                self.project_menu(HubView::Browse);
                self.start_session_list_refresh(backend);
                self.show_hint(format!(
                    "Imported {} projects and {} assignments",
                    count.projects, count.sessions
                ));
            }
            Action::UseCurrent(id) => self.launch_project_once(config, backend, &id, None).await?,
            _ => unreachable!("navigation handled by activate_project"),
        }
        Ok(())
    }

    async fn launch_project_once<S: AppShellBackend>(
        &mut self,
        config: &Config,
        backend: &mut S,
        id: &str,
        dir: Option<PathBuf>,
    ) -> Result<()> {
        let mut project = self
            .projects
            .group(id)
            .ok_or_else(|| eyre!("project was deleted"))?
            .project
            .clone();
        project.roots.clear();
        if let Some(dir) = dir {
            let lib = self
                .projects
                .library
                .as_ref()
                .ok_or_else(|| eyre!("project catalog unavailable"))?;
            let harness = Harness::of_provider(
                self.next_model_provider
                    .as_deref()
                    .unwrap_or(&self.model_provider_id),
            );
            project
                .roots
                .insert(lib.host(harness)?.to_owned(), vec![dir]);
        }
        self.project_menu(HubView::Browse);
        self.new_session_in(config, backend, Some(&project)).await
    }

    pub(super) async fn handle_project_editor<S: AppShellBackend>(
        &mut self,
        key: KeyEvent,
        config: &Config,
        backend: &mut S,
    ) -> bool {
        let Some(editor) = self.projects.editor.as_mut() else {
            return false;
        };
        match key.code {
            KeyCode::Esc => {
                self.projects.editor = None;
                return true;
            }
            KeyCode::Backspace => {
                editor.text.pop();
                return true;
            }
            KeyCode::Tab if matches!(editor.action, Action::Roots(_)) => {
                editor.text.push('\n');
                return true;
            }
            KeyCode::Char('u') if key.modifiers == KeyModifiers::CONTROL => {
                editor.text.clear();
                return true;
            }
            KeyCode::Char(c)
                if key.modifiers.is_empty() || key.modifiers == KeyModifiers::SHIFT =>
            {
                editor.text.push(c);
                return true;
            }
            KeyCode::Enter => {}
            _ => return true,
        }
        let Some(Editor { action, text }) = self.projects.editor.take() else {
            return false;
        };
        let result: Result<()> = async {
            let lib = self
                .projects
                .library
                .clone()
                .ok_or_else(|| eyre!("project catalog unavailable"))?;
            match &action {
                Action::Create(thread) => {
                    let session = thread.map(|t| t.id.to_string());
                    let source = thread.map(|t| lib.source(t.harness)).transpose()?;
                    let id = lib
                        .db
                        .create(&text, source.zip(session.as_deref()))
                        .await
                        .map_err(|e| eyre!("{e:#}"))?;
                    self.projects.expanded.insert(id.0);
                }
                Action::Rename(id) => lib
                    .db
                    .rename(&ProjectId(id.clone()), &text)
                    .await
                    .map_err(|e| eyre!("{e:#}"))?,
                Action::Roots(id) => {
                    let paths: Vec<_> = text
                        .lines()
                        .filter(|s| !s.trim().is_empty())
                        .map(PathBuf::from)
                        .collect();
                    let host = lib.host(self.harness())?;
                    ensure!(
                        paths.iter().all(|p| absolute_on_host(p, host)),
                        "enter absolute directory paths"
                    );
                    lib.db
                        .set_roots(&ProjectId(id.clone()), host, &paths)
                        .await
                        .map_err(|e| eyre!("{e:#}"))?;
                }
                Action::ChooseDirectory(id) => {
                    let path = PathBuf::from(&text);
                    let harness = Harness::of_provider(
                        self.next_model_provider
                            .as_deref()
                            .unwrap_or(&self.model_provider_id),
                    );
                    ensure!(
                        absolute_on_host(&path, lib.host(harness)?),
                        "enter an absolute directory"
                    );
                    self.launch_project_once(config, backend, id, Some(path))
                        .await?;
                }
                _ => unreachable!("only edit actions open an editor"),
            }
            Ok(())
        }
        .await;
        match result {
            Ok(()) => {
                self.project_menu(HubView::Browse);
                self.start_session_list_refresh(backend);
            }
            Err(err) => {
                self.projects.editor = Some(Editor { action, text });
                self.projects.error = Some(err.to_string());
            }
        }
        true
    }
}
