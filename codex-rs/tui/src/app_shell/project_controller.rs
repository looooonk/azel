use super::DashboardRoute;
use super::ShellState;
use super::backend::AppShellBackend;
use super::project_hub::Action;
use super::project_hub::Direction;
use super::project_hub::HubView;
use crate::legacy_core::config::Config;
use color_eyre::Result;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;

impl ShellState {
    pub(super) fn refresh_projects<S: AppShellBackend>(&mut self, backend: &S) {
        self.load_project_groups(backend, Vec::new());
    }

    pub(super) fn poll_project_catalog<S: AppShellBackend>(&mut self, backend: &S) {
        // Membership can change in another window. Reuse unchanged groups on
        // idle polls, with periodic reconciliation for remote transcript changes.
        let recent = self
            .projects
            .last_full_refresh
            .is_some_and(|last| last.elapsed() < std::time::Duration::from_secs(60));
        let cached = if recent {
            self.projects.groups.clone()
        } else {
            Vec::new()
        };
        self.load_project_groups(backend, cached);
    }

    fn load_project_groups<S: AppShellBackend>(
        &mut self,
        backend: &S,
        cached: Vec<super::project_hub::Group>,
    ) {
        if !self.dashboard_visible || self.dashboard_route != DashboardRoute::Sessions {
            return;
        }
        if cached.is_empty() {
            self.projects.last_full_refresh = Some(std::time::Instant::now());
        }
        let handle = backend.app_server_request_handle();
        let Some(lib) = self.projects.library.clone() else {
            return;
        };
        let mut pages: std::collections::HashMap<_, _> = self
            .projects
            .groups
            .iter()
            .map(|g| (g.project.id.0.clone(), g.pages.clone()))
            .collect();
        if let Some((id, stack)) = &self.projects.requested_page {
            pages.insert(id.clone(), stack.clone());
        }
        let params = self.session_list.list_params_with_cursor(None);
        if let Some(task) = self.projects.task.take() {
            task.abort();
        }
        let fallback_cwd = codex_utils_absolute_path::AbsolutePathBuf::try_from(
            std::path::PathBuf::from(&self.cwd),
        )
        .ok();
        let bridged = super::project_catalog::BridgedChats {
            claude: backend
                .claude_host()
                .zip(fallback_cwd.clone())
                .map(|(host, fallback_cwd)| super::project_catalog::ClaudeChats {
                    host,
                    fallback_cwd,
                }),
            antigravity: backend.antigravity_host().zip(fallback_cwd).map(
                |(host, fallback_cwd)| super::project_catalog::AntigravityChats {
                    host,
                    fallback_cwd,
                },
            ),
        };
        self.projects.task = Some(tokio::spawn(super::project_catalog::load(
            lib,
            handle,
            params,
            pages,
            bridged,
            self.projects.expanded.clone(),
            cached,
        )));
    }

    pub(super) async fn poll_projects(&mut self) -> bool {
        let mut changed = false;
        if self
            .projects
            .preview_task
            .as_ref()
            .is_some_and(tokio::task::JoinHandle::is_finished)
            && let Some(task) = self.projects.preview_task.take()
        {
            match task.await {
                Ok(Ok(preview)) => {
                    self.projects.preview = Some(preview);
                    self.projects.selected = None;
                    self.projects.step(Direction::Next);
                }
                Ok(Err(err)) => {
                    self.projects.error = Some(format!("Could not preview import · {err}"))
                }
                Err(err) => self.projects.error = Some(err.to_string()),
            }
            changed = true;
        }
        if !self
            .projects
            .task
            .as_ref()
            .is_some_and(tokio::task::JoinHandle::is_finished)
        {
            return changed;
        }
        let Some(task) = self.projects.task.take() else {
            return false;
        };
        self.projects.requested_page = None;
        match task.await {
            Ok(Ok(groups)) => {
                let selected = self.projects.selected.and_then(|i| {
                    self.projects
                        .rows(self.projects.width.get())
                        .get(i)?
                        .action
                        .clone()
                });
                if let Some((_, chat)) = &self.projects.new_chat
                    && groups
                        .iter()
                        .any(|group| group.chats.iter().any(|listed| listed.id == chat.id))
                {
                    self.projects.new_chat = None;
                }
                self.projects.groups = groups;
                self.projects.load_error = None;
                if let Some(action) = selected {
                    self.projects.selected = self
                        .projects
                        .rows(self.projects.width.get())
                        .iter()
                        .position(|row| row.action.as_ref() == Some(&action));
                }
                if let Some(settings) = &self.projects.settings
                    && self.projects.group(&settings.id).is_none()
                {
                    self.projects.settings = None;
                    self.projects.editor = None;
                }
            }
            Ok(Err(err)) => {
                self.projects.load_error = Some(format!("Could not load projects · {err}"))
            }
            Err(err) => self.projects.load_error = Some(err.to_string()),
        }
        true
    }

    pub(super) fn project_menu(&mut self, view: HubView) {
        self.projects.editor = None;
        self.projects.settings = None;
        self.projects.view = view;
        self.projects.selected = None;
        self.projects.error = None;
        self.projects.step(Direction::Next);
        self.session_list.focused = true;
        self.dashboard_scroll.set(0);
    }

    pub(super) async fn activate_project<S: AppShellBackend>(
        &mut self,
        action: Action,
        config: &Config,
        backend: &mut S,
    ) {
        self.projects.error = None;
        let result: Result<()> = async {
            match action {
                Action::Back => {
                    if matches!(self.projects.view, HubView::Launch(_)) {
                        self.cancel_harness_replacement();
                    }
                    if let Some(task) = self.projects.preview_task.take() {
                        task.abort();
                    }
                    self.projects.preview = None;
                    self.project_menu(HubView::Browse);
                }
                Action::Details(id) => {
                    if let Some(group) = self.projects.group(&id) {
                        self.projects.settings =
                            Some(super::project_settings::Settings::new(&group.project));
                    }
                    self.session_list.focused = true;
                }
                Action::Delete(_) => {
                    if let Some(settings) = &mut self.projects.settings {
                        settings.confirm_delete();
                    }
                }
                Action::Move(thread) => self.project_menu(HubView::Move(thread)),
                Action::Toggle(id) => {
                    if !self.projects.expanded.remove(&id) {
                        self.projects.expanded.insert(id);
                    }
                    self.poll_project_catalog(backend);
                }
                Action::Page(id, forward) => {
                    if self.projects.page(&id, forward) {
                        self.poll_project_catalog(backend);
                    }
                }
                Action::Open(id, thread) => {
                    let Some(group) = self.projects.group(&id) else {
                        return Ok(());
                    };
                    let cwd = group
                        .chats
                        .iter()
                        .find(|c| c.id == thread)
                        .map(|c| c.cwd.clone());
                    self.resume_workspace_session(config, backend, thread, cwd);
                }
                Action::New(id) => {
                    self.projects.settings = None;
                    let project = self.projects.group(&id).map(|g| g.project.clone());
                    if let Some(project) = project {
                        self.new_session_in(config, backend, Some(&project)).await?;
                    }
                }
                Action::Assign(thread, id) => {
                    self.assign_project(thread.harness, thread.id, id.as_deref())
                        .await?;
                    if thread.id == self.thread_id
                        && thread.harness == self.harness()
                        && self.session_list.waiting_for_new_chat()
                    {
                        self.show_new_session(id.clone());
                    }
                    self.project_menu(HubView::Browse);
                    self.start_session_list_refresh(backend);
                    self.show_hint(if id.is_some() {
                        "Moved chat to project"
                    } else {
                        "Removed chat from project"
                    });
                }
                action => self.manage_project(action, config, backend).await?,
            }
            Ok(())
        }
        .await;
        if let Err(err) = result {
            self.project_action_error(&err);
        }
    }

    pub(super) fn report_resume_error(
        &mut self,
        thread_id: codex_protocol::ThreadId,
        err: &color_eyre::Report,
    ) {
        if format!("{err:#}").contains("active writer") {
            // A catalog refresh will recheck this hint. A click always retries the actual resume.
            self.session_list.mark_external_writer(thread_id);
            for chat in self
                .projects
                .groups
                .iter_mut()
                .flat_map(|group| &mut group.chats)
                .filter(|chat| chat.id == thread_id)
            {
                chat.external_writer = true;
            }
        } else {
            self.projects.failed_resumes.insert(thread_id);
        }
        if !self.session_working() {
            self.status = "ready".into();
        }
        self.project_action_error(err);
    }

    pub(super) fn project_action_error(&mut self, err: &color_eyre::Report) {
        let detail = format!("{err:#}");
        let message = if detail.contains("active writer") {
            "This chat is open in another Codex session. Close it there and retry.".into()
        } else {
            detail
        };
        if self.dashboard_visible && self.dashboard_route == DashboardRoute::Sessions {
            self.projects.error = Some(message);
            self.dashboard_scroll.set(0);
        }
    }

    pub(super) async fn handle_project_key<S: AppShellBackend>(
        &mut self,
        key: KeyEvent,
        config: &Config,
        backend: &mut S,
    ) -> bool {
        if self.projects.editor.is_some() {
            return self.handle_project_editor(key, config, backend).await;
        }
        if self.projects.settings.is_some() {
            self.handle_project_settings_key(key, config, backend).await;
            return true;
        }
        if !super::is_unmodified_action_key(key) {
            return false;
        }
        if self.projects.selected.is_none() {
            match key.code {
                KeyCode::Up | KeyCode::Char('k')
                    if self.session_list.at_top() && !self.projects.groups.is_empty() =>
                {
                    self.projects.step(Direction::Previous);
                    return true;
                }
                KeyCode::Char('p') => {
                    self.project_menu(HubView::Browse);
                    return true;
                }
                KeyCode::Char('m') if !self.session_list.show_archived() => {
                    if let Some(id) = self.session_list.selected_thread_id() {
                        self.project_menu(HubView::Move(self.project_chat(id)));
                    }
                    return true;
                }
                _ => return false,
            }
        }
        let rows = self.projects.rows(self.projects.width.get().max(1));
        let row = self.projects.selected.and_then(|i| rows.get(i));
        let action = match key.code {
            KeyCode::Enter | KeyCode::Char('r') => row.and_then(|r| r.action.clone()),
            KeyCode::Char('[' | ']') => row.and_then(|row| {
                let Action::Toggle(id) = row.action.as_ref()? else {
                    return None;
                };
                super::project_buttons::reorder(
                    &self.projects,
                    id,
                    if key.code == KeyCode::Char('[') {
                        azel_projects::OrderChange::Earlier
                    } else {
                        azel_projects::OrderChange::Later
                    },
                )
            }),
            KeyCode::Char('m' | '.') => row.and_then(|r| r.more.clone()),
            KeyCode::Down | KeyCode::Char('j') => {
                self.projects.step(Direction::Next);
                None
            }
            KeyCode::Up | KeyCode::Char('k') => {
                self.projects.step(Direction::Previous);
                None
            }
            KeyCode::Esc if !matches!(self.projects.view, HubView::Browse) => Some(Action::Back),
            KeyCode::Char('/' | 'v') => {
                self.projects.selected = None;
                self.projects.reveal.set(true);
                return false;
            }
            KeyCode::Esc | KeyCode::Char('p') => {
                self.projects.selected = None;
                self.projects.reveal.set(true);
                None
            }
            _ => return true,
        };
        if let Some(action) = action {
            self.activate_project(action, config, backend).await;
        }
        true
    }
}
