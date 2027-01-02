//! Which dashboard pane owns the keyboard, and the keys that select, focus, and drive panes.

use crate::app_shell::DashboardRouteStep;
use crate::app_shell::ShellState;
use crate::app_shell::backend::AppShellBackend;
use crate::app_shell::dashboard_route_from_key;
use crate::app_shell::dashboard_route_step_from_key;
use crate::app_shell::navigation::DashboardRoute;
use crate::app_shell::project_hub::HubView;
use crate::key_hint;
use crate::legacy_core::config::Config;
use crate::text_input::text_input_action_from_key;
use color_eyre::Result;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;

const DASHBOARD_PAGE_SCROLL_STEP: usize = 8;

impl ShellState {
    /// The pane that receives keys: the visible route's, when that route's own focus flag is set.
    ///
    /// `dashboard_focused` is broader. It also counts a flag left set for another route, which
    /// keeps keys out of the composer without giving them to a pane.
    pub(super) fn focused_dashboard_pane(&self) -> Option<DashboardRoute> {
        let focused = match self.dashboard_route {
            DashboardRoute::Sessions => self.session_list.focused,
            DashboardRoute::Settings => self.settings.focused,
            DashboardRoute::Agents => self.agents_focused,
            DashboardRoute::Status => false,
        };
        (self.dashboard_visible && focused).then_some(self.dashboard_route)
    }

    /// Whether the focused pane is reading literal text instead of commands.
    pub(super) fn dashboard_pane_edits_text(&self) -> bool {
        match self.focused_dashboard_pane() {
            Some(DashboardRoute::Sessions) => {
                self.session_list.search_active() || self.session_list.renaming()
            }
            Some(DashboardRoute::Settings) => self.settings.editing(),
            Some(DashboardRoute::Agents | DashboardRoute::Status) | None => false,
        }
    }

    pub(super) fn release_dashboard_focus(&mut self) {
        self.session_list.focused = false;
        self.settings.focused = false;
        self.agents_focused = false;
    }

    /// Focus the current route's pane, if it has one, and scroll it to the top.
    pub(super) fn focus_dashboard_pane(&mut self) {
        match self.dashboard_route {
            DashboardRoute::Sessions => self.session_list.focused = true,
            DashboardRoute::Agents => self.agents_focused = true,
            DashboardRoute::Settings => {
                self.settings.focused = true;
                self.settings.reveal_selection.set(true);
            }
            DashboardRoute::Status => {}
        }
        if self.dashboard_focused() {
            self.dashboard_scroll.set(0);
        }
    }

    /// Keep the session list and new sessions reachable while a request waits for an answer.
    pub(super) async fn handle_dashboard_key_during_request<S>(
        &mut self,
        key: KeyEvent,
        config: &Config,
        app_server: &mut S,
    ) -> Result<bool>
    where
        S: AppShellBackend,
    {
        if dashboard_route_from_key(key) == Some(DashboardRoute::Sessions) {
            self.dashboard_visible = true;
            self.set_dashboard_route(DashboardRoute::Sessions);
            self.session_list.focused = true;
            self.start_session_list_refresh(app_server);
            return Ok(true);
        }
        if key_hint::ctrl(KeyCode::Char('n')).is_press(key) {
            self.start_new_session(config, app_server).await?;
            return Ok(true);
        }
        if self.browsing_sessions_with_request() {
            self.handle_session_list_key(key, config, app_server)
                .await?;
            return Ok(true);
        }
        Ok(false)
    }

    /// Select a route by its own key, or step to a neighboring one. Selecting the route that is
    /// already on screen focuses its pane.
    pub(super) fn handle_dashboard_route_key<S>(&mut self, key: KeyEvent, app_server: &S) -> bool
    where
        S: AppShellBackend,
    {
        if let Some(route) = dashboard_route_from_key(key) {
            let route_already_visible = self.dashboard_visible && self.dashboard_route == route;
            self.dashboard_visible = true;
            self.set_dashboard_route(route);
            self.release_dashboard_focus();
            if route_already_visible {
                self.focus_dashboard_pane();
            }
            if self.session_list.focused && !self.projects.groups.is_empty() {
                self.project_menu(HubView::Browse);
            }
            if route == DashboardRoute::Sessions {
                self.start_session_list_refresh(app_server);
            }
            return true;
        }
        // Word-motion keys double as route steps, so a pane or composer reading text keeps them.
        if self.composer.is_empty()
            && (self.dashboard_focused() && !self.dashboard_pane_edits_text()
                || text_input_action_from_key(key).is_none())
            && let Some(step) =
                dashboard_route_step_from_key(key, /*allow_word_motion_fallback*/ true)
        {
            let route = match step {
                DashboardRouteStep::Previous => self.dashboard_route.previous(),
                DashboardRouteStep::Next => self.dashboard_route.next(),
            };
            self.set_dashboard_route(route);
            if route == DashboardRoute::Sessions {
                self.start_session_list_refresh(app_server);
            }
            self.release_dashboard_focus();
            return true;
        }
        false
    }

    /// Offer a key to the focused pane, then to dashboard scrolling.
    pub(super) async fn handle_dashboard_pane_key<S>(
        &mut self,
        key: KeyEvent,
        config: &Config,
        app_server: &mut S,
    ) -> Result<bool>
    where
        S: AppShellBackend,
    {
        let consumed = match self.focused_dashboard_pane() {
            Some(DashboardRoute::Sessions) => {
                self.handle_session_list_key(key, config, app_server)
                    .await?
            }
            Some(DashboardRoute::Settings) => self.handle_settings_key(key, app_server).await?,
            Some(DashboardRoute::Agents) => match key.code {
                KeyCode::Enter if key.modifiers == KeyModifiers::NONE => {
                    self.open_selected_agent_log(config, app_server);
                    true
                }
                KeyCode::Char('m') if key.modifiers == KeyModifiers::NONE => {
                    self.open_agent_panel(app_server);
                    true
                }
                _ => self.handle_agent_activity_key(key),
            },
            Some(DashboardRoute::Status) | None => false,
        };
        if consumed {
            return Ok(true);
        }
        // The settings route scrolls even while the composer has focus.
        if self.dashboard_visible
            && self.dashboard_route == DashboardRoute::Settings
            && key.modifiers == KeyModifiers::NONE
            && matches!(key.code, KeyCode::PageUp | KeyCode::PageDown)
        {
            let scroll = self.dashboard_scroll.get();
            self.dashboard_scroll.set(if key.code == KeyCode::PageUp {
                scroll.saturating_sub(DASHBOARD_PAGE_SCROLL_STEP)
            } else {
                scroll.saturating_add(DASHBOARD_PAGE_SCROLL_STEP)
            });
            return Ok(true);
        }
        // A focused dashboard swallows plain keys it does not use, so they never reach the draft.
        Ok(self.dashboard_focused()
            && matches!(key.modifiers, KeyModifiers::NONE | KeyModifiers::SHIFT))
    }
}

#[cfg(test)]
#[path = "dashboard_keys_tests.rs"]
mod tests;
