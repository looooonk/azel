//! Loads pages of the session list in the background.

use super::SessionListLoad;
use super::lookup::LookupResult;
use super::lookup::LookupSlot;
use super::lookup::with_deadline;
use crate::app_shell::DashboardRoute;
use crate::app_shell::ShellState;
use crate::app_shell::backend::AppShellBackend;
use crate::app_shell::backend::SessionBackend;
use codex_app_server_protocol::ThreadListParams;
use codex_app_server_protocol::ThreadListResponse;
use codex_protocol::ThreadId;
use futures::FutureExt;

const SESSION_LIST_REFRESH: &str = "session list refresh";

/// The session-list lookup.
///
/// It moves with the navigation selection when another open session takes
/// focus, so its answers depend on the list's own revision and never on which
/// session asked for them.
#[derive(Default)]
pub(in crate::app_shell) struct CatalogLookup {
    lookup: LookupSlot<SessionListPage>,
    /// What the running lookup asked for.
    params: Option<ThreadListParams>,
    /// The selection that asked for the next page. If it is still selected when
    /// the page arrives, the selection moves down into that page.
    advance_on_append_from: Option<ThreadId>,
}

struct SessionListPage {
    load: SessionListLoad,
    result: LookupResult<ThreadListResponse>,
}

impl CatalogLookup {
    pub(super) fn is_running(&self) -> bool {
        self.lookup.is_running()
    }

    pub(super) fn cancel(&mut self) {
        self.lookup.cancel();
        self.params = None;
        self.advance_on_append_from = None;
    }
}

impl ShellState {
    pub(in crate::app_shell) fn start_session_list_refresh<S>(&mut self, app_server: &S)
    where
        S: AppShellBackend,
    {
        self.session_hydration.catalog.advance_on_append_from = None;
        self.refresh_projects(app_server);
        let params = self.session_list.first_page_params();
        self.start_session_list_lookup(app_server, params, SessionListLoad::Replace);
    }

    pub(in crate::app_shell) fn start_session_list_next_page<S>(&mut self, app_server: &S)
    where
        S: SessionBackend,
    {
        let Some(params) = self.session_list.next_page_params() else {
            return;
        };
        self.session_hydration.catalog.advance_on_append_from =
            self.session_list.selected_thread_id();
        self.start_session_list_lookup(app_server, params, SessionListLoad::Append);
    }

    pub(in crate::app_shell) fn fill_session_viewport<S: SessionBackend>(
        &mut self,
        app_server: &S,
    ) {
        if self.dashboard_visible
            && self.dashboard_route == DashboardRoute::Sessions
            && !self.session_hydration.catalog.is_running()
            && self.session_list.needs_viewport_fill()
            && let Some(params) = self.session_list.next_page_params()
        {
            self.start_session_list_lookup(app_server, params, SessionListLoad::Append);
        }
    }

    fn start_session_list_lookup<S>(
        &mut self,
        app_server: &S,
        params: ThreadListParams,
        load: SessionListLoad,
    ) where
        S: SessionBackend,
    {
        let catalog = &self.session_hydration.catalog;
        if catalog.is_running() && catalog.params.as_ref() == Some(&params) {
            return;
        }

        let scope = self.lookup_scope();
        self.begin_session_list_refresh();
        let lookup = app_server.thread_list_in_background(params.clone());
        let catalog = &mut self.session_hydration.catalog;
        catalog.params = Some(params);
        catalog.lookup.start(
            scope,
            with_deadline(SESSION_LIST_REFRESH, lookup)
                .map(move |result| SessionListPage { load, result }),
        );
    }

    pub(super) async fn poll_session_list(&mut self) -> bool {
        let catalog = &mut self.session_hydration.catalog;
        let Some(finished) = catalog.lookup.take_finished().await else {
            return false;
        };
        catalog.params = None;
        match finished {
            Ok(lookup) => self.finish_session_list_refresh(
                lookup.revision,
                lookup.value.load,
                lookup.value.result,
            ),
            Err(err) => {
                if !err.is_cancelled() {
                    tracing::warn!(%err, "{SESSION_LIST_REFRESH} task failed");
                }
                false
            }
        }
    }

    /// Cancels the running lookup and rejects any answer it already produced.
    pub(in crate::app_shell) fn invalidate_session_list_refresh(&mut self) {
        let catalog = &mut self.session_hydration.catalog;
        catalog.cancel();
        catalog.lookup.supersede();
    }

    pub(in crate::app_shell) fn begin_session_list_refresh(&mut self) -> u64 {
        let lookup = &mut self.session_hydration.catalog.lookup;
        lookup.supersede();
        lookup.revision()
    }

    /// Applies the answer to the refresh that `revision` began. Returns `false`
    /// without changing the list if a newer refresh has replaced it.
    pub(in crate::app_shell) fn finish_session_list_refresh(
        &mut self,
        revision: u64,
        load: SessionListLoad,
        result: LookupResult<ThreadListResponse>,
    ) -> bool {
        let catalog = &mut self.session_hydration.catalog;
        if revision != catalog.lookup.revision() {
            return false;
        }
        let advance_from = catalog.advance_on_append_from.take();
        match result {
            Ok(response) => match load {
                SessionListLoad::Replace => self
                    .session_list
                    .replace_thread_page(response.data, response.next_cursor),
                SessionListLoad::Append => {
                    self.session_list
                        .append_thread_page(response.data, response.next_cursor);
                    if advance_from.is_some()
                        && advance_from == self.session_list.selected_thread_id()
                    {
                        self.session_list.move_selection_down();
                    }
                }
            },
            Err(err) => self.session_list.set_error(err),
        }
        true
    }
}

#[cfg(test)]
#[path = "catalog_tests.rs"]
mod tests;
