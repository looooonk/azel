use crate::text_input::EditableText;
use crate::text_input::TextInputAction;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadListCwdFilter;
use codex_app_server_protocol::ThreadListParams;
use codex_app_server_protocol::ThreadSortKey;
use codex_protocol::ThreadId;
use std::cell::Cell;
use std::collections::HashSet;
use std::path::PathBuf;

mod rows;
pub(super) use rows::harness_color;
pub(super) use rows::harness_mark;
pub(super) use rows::highlight_active_chat;
pub(super) use rows::row_highlight;

pub(super) const SESSION_LIST_LIMIT: u32 = 20;

/// Some servers return short pages even when they have a continuation. Assemble a complete
/// window before publishing it so the visible list changes in a single frame.
pub(super) async fn load_page<F, Fut>(
    mut params: ThreadListParams,
    mut fetch: F,
) -> color_eyre::Result<codex_app_server_protocol::ThreadListResponse>
where
    F: FnMut(ThreadListParams) -> Fut,
    Fut: std::future::Future<
            Output = color_eyre::Result<codex_app_server_protocol::ThreadListResponse>,
        >,
{
    let limit = params.limit.unwrap_or(SESSION_LIST_LIMIT) as usize;
    let mut cursors: HashSet<String> = params.cursor.iter().cloned().collect();
    let mut page = fetch(params.clone()).await?;
    let mut ids: HashSet<_> = page.data.iter().map(|t| t.id.clone()).collect();
    while page.data.len() < limit {
        let Some(cursor) = page.next_cursor.take() else {
            break;
        };
        if !cursors.insert(cursor.clone()) {
            break;
        }
        params.cursor = Some(cursor);
        params.limit = Some((limit - page.data.len()) as u32);
        let next = fetch(params.clone()).await?;
        page.data
            .extend(next.data.into_iter().filter(|t| ids.insert(t.id.clone())));
        page.next_cursor = next.next_cursor;
        if let Some(states) = next.read_states {
            page.read_states
                .get_or_insert_with(Default::default)
                .extend(states);
        }
    }
    Ok(page)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum SessionSearchOutcome {
    LocalFilterOnly,
    RefreshList,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum SessionListHit {
    NewSession,
    Thread(ThreadId),
}

#[derive(Debug, Clone, Default)]
pub(super) struct SessionListState {
    all_rows: Vec<SessionRow>,
    // Locally open chats can be ephemeral or outside the fetched catalog page.
    open_rows: Vec<SessionRow>,
    new_chat: Option<SessionRow>,
    rows: Vec<SessionRow>,
    selected: usize,
    scroll_top: Cell<usize>,
    visible_rows: Cell<usize>,
    pub(super) focused: bool,
    search_active: bool,
    search_query: EditableText,
    show_archived: bool,
    rename_draft: Option<EditableText>,
    last_error: Option<String>,
    loaded: bool,
    next_cursor: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct SessionRow {
    pub(super) thread_id: ThreadId,
    title: String,
    preview: String,
    last_message_at_ms: Option<i64>,
    cwd: PathBuf,
    external_writer: bool,
    harness: crate::harness::Harness,
}

impl SessionListState {
    pub(super) fn remember_open(&mut self, shell: &super::ShellState) {
        let id = shell.thread_id;
        if self.open_rows.iter().any(|row| row.thread_id == id) {
            return;
        }
        let row = self
            .rows
            .iter()
            .find(|row| row.thread_id == id)
            .cloned()
            .unwrap_or_else(|| {
                SessionRow::new_chat(
                    id,
                    shell
                        .thread_name
                        .clone()
                        .or_else(|| {
                            shell
                                .transcript
                                .iter()
                                .find(|line| line.kind == super::TranscriptKind::User)
                                .and_then(|line| line.text.lines().next())
                                .map(str::to_owned)
                        })
                        .unwrap_or_else(|| "Untitled chat".into()),
                    shell.cwd.clone().into(),
                    shell.harness(),
                )
            });
        let selected = self.selected_thread_id();
        self.open_rows.push(row);
        self.apply_search_filter();
        if let Some(index) = self
            .rows
            .iter()
            .position(|row| Some(row.thread_id) == selected)
        {
            self.selected = index;
        }
    }

    pub(super) fn forget_open(&mut self, id: ThreadId) {
        self.open_rows.retain(|row| row.thread_id != id);
        if self
            .new_chat
            .as_ref()
            .is_some_and(|chat| chat.thread_id == id)
        {
            self.new_chat = None;
        }
        self.apply_search_filter();
        self.normalize_selection_and_scroll();
    }

    pub(super) fn first_page_params(&mut self) -> ThreadListParams {
        self.next_cursor = None;
        self.list_params_with_cursor(None)
    }

    pub(super) fn next_page_params(&self) -> Option<ThreadListParams> {
        self.next_cursor
            .clone()
            .map(|cursor| self.list_params_with_cursor(Some(cursor)))
    }

    pub(super) fn list_params_with_cursor(&self, cursor: Option<String>) -> ThreadListParams {
        ThreadListParams {
            include_attached_threads: false,
            included_thread_ids: None,
            current_account_only: true,
            attached_to_thread_id: None,
            excluded_thread_ids: None,
            originators: None,
            project_id: None,
            section_id: None,
            cursor,
            limit: Some(SESSION_LIST_LIMIT),
            sort_key: Some(ThreadSortKey::RecencyAt),
            sort_direction: None,
            model_providers: Some(Vec::new()),
            source_kinds: Some(crate::resume_source_kinds(
                /*include_non_interactive*/ true,
            )),
            archived: Some(self.show_archived),
            cwd: None::<ThreadListCwdFilter>,
            use_state_db_only: false,
            search_term: (!self.search_active && !self.search_query.text().trim().is_empty())
                .then(|| self.search_query.text().trim().to_string()),
            parent_thread_id: None,
            ancestor_thread_id: None,
        }
    }

    pub(super) fn waiting_for_new_chat(&self) -> bool {
        self.new_chat.is_some()
    }

    pub(super) fn set_new_chat(&mut self, row: Option<SessionRow>) {
        self.new_chat = row;
        self.apply_search_filter();
        self.normalize_selection_and_scroll();
    }

    pub(super) fn replace_threads(&mut self, threads: Vec<Thread>) {
        self.replace_thread_page(threads, /*next_cursor*/ None);
    }

    pub(super) fn replace_thread_page(
        &mut self,
        threads: Vec<Thread>,
        next_cursor: Option<String>,
    ) {
        self.all_rows = threads
            .into_iter()
            .filter_map(SessionRow::from_thread)
            .collect();
        self.next_cursor = next_cursor;
        self.apply_search_filter();
        self.normalize_selection_and_scroll();
        self.loaded = true;
        self.last_error = None;
    }

    pub(super) fn append_thread_page(&mut self, threads: Vec<Thread>, next_cursor: Option<String>) {
        let mut existing = self
            .all_rows
            .iter()
            .map(|row| row.thread_id)
            .collect::<HashSet<_>>();
        self.all_rows.extend(
            threads
                .into_iter()
                .filter_map(SessionRow::from_thread)
                .filter(|row| existing.insert(row.thread_id)),
        );
        // A repeated cursor cannot produce another page.
        self.next_cursor = next_cursor.filter(|cursor| self.next_cursor.as_ref() != Some(cursor));
        self.apply_search_filter();
        self.normalize_selection_and_scroll();
        self.loaded = true;
        self.last_error = None;
    }

    pub(super) fn set_error(&mut self, message: impl Into<String>) {
        self.last_error = Some(message.into());
        self.loaded = true;
    }

    pub(super) fn at_top(&self) -> bool {
        self.selected == 0
    }

    pub(super) fn move_selection_up(&mut self) {
        self.selected = self.selected.saturating_sub(1);
        self.keep_selection_visible();
    }

    pub(super) fn move_selection_down(&mut self) -> bool {
        let selected = self.selected;
        self.selected = self
            .selected
            .saturating_add(1)
            .min(self.rows.len().saturating_sub(1));
        self.keep_selection_visible();
        self.selected != selected
    }

    pub(super) fn has_more(&self) -> bool {
        self.next_cursor.is_some()
    }

    pub(super) fn selected_thread_id(&self) -> Option<ThreadId> {
        self.rows.get(self.selected).map(|row| row.thread_id)
    }

    pub(super) fn harness_for_thread(&self, thread: ThreadId) -> Option<crate::harness::Harness> {
        self.rows
            .iter()
            .chain(self.new_chat.iter())
            .find(|r| r.thread_id == thread)
            .map(|r| r.harness)
    }

    pub(super) fn mark_external_writer(&mut self, id: ThreadId) {
        for row in self
            .all_rows
            .iter_mut()
            .chain(&mut self.rows)
            .filter(|row| row.thread_id == id)
        {
            row.external_writer = true;
        }
    }

    pub(super) fn cwd_for_thread(&self, thread_id: ThreadId) -> Option<&PathBuf> {
        self.rows
            .iter()
            .find(|row| row.thread_id == thread_id)
            .map(|row| &row.cwd)
    }

    pub(super) fn selected_line(&self, visible_rows: usize) -> usize {
        let leading = self.leading_line_count();
        if self.rows.is_empty() {
            return leading.saturating_sub(1);
        }
        leading
            + self
                .selected
                .saturating_sub(self.normalized_scroll_top(visible_rows))
    }

    pub(super) fn is_new_session_line(&self, line: usize) -> bool {
        !self.show_archived && line == 1
    }

    pub(super) fn thread_index_at_line(&self, line: usize) -> Option<usize> {
        let offset = line.checked_sub(self.leading_line_count())?;
        let visible = self.visible_rows.get();
        let index = self.normalized_scroll_top(visible) + offset;
        (offset < visible && index < self.rows.len()).then_some(index)
    }

    pub(super) fn hit_at_line(&mut self, line: usize) -> Option<SessionListHit> {
        self.focused = true;
        if self.is_new_session_line(line) {
            return Some(SessionListHit::NewSession);
        }
        self.selected = self.thread_index_at_line(line)?;
        Some(SessionListHit::Thread(self.rows[self.selected].thread_id))
    }

    pub(super) fn selected_title(&self) -> Option<&str> {
        self.rows.get(self.selected).map(|row| row.title.as_str())
    }

    pub(super) fn selected_is_current(&self, thread_id: ThreadId) -> bool {
        self.selected_thread_id() == Some(thread_id)
    }

    pub(super) fn remove_selected(&mut self) -> Option<SessionRow> {
        if self.rows.is_empty() {
            return None;
        }
        let removed = self.rows.remove(self.selected);
        self.open_rows
            .retain(|row| row.thread_id != removed.thread_id);
        self.all_rows
            .retain(|row| row.thread_id != removed.thread_id);
        self.apply_search_filter();
        self.normalize_selection_and_scroll();
        Some(removed)
    }

    pub(super) fn remove_thread(&mut self, thread_id: ThreadId) {
        self.open_rows.retain(|row| row.thread_id != thread_id);
        self.all_rows.retain(|row| row.thread_id != thread_id);
        self.apply_search_filter();
        self.normalize_selection_and_scroll();
    }

    pub(super) fn awaiting_catalog_entry(&self, id: ThreadId) -> bool {
        !self.show_archived
            && self.search_query.is_empty()
            && self
                .new_chat
                .iter()
                .chain(&self.open_rows)
                .any(|r| r.thread_id == id && r.last_message_at_ms.is_some())
            && !self.all_rows.iter().any(|r| r.thread_id == id)
    }

    pub(super) fn record_user_message(&mut self, id: ThreadId, at_ms: i64, text: &str) -> bool {
        let mut changed = false;
        for row in self
            .all_rows
            .iter_mut()
            .chain(&mut self.open_rows)
            .chain(&mut self.new_chat)
            .filter(|r| r.thread_id == id)
        {
            if row.last_message_at_ms.is_none()
                && row.title == "Untitled chat"
                && let Some(first_line) = text.lines().map(str::trim).find(|line| !line.is_empty())
            {
                row.title = first_line.chars().take(200).collect();
            }
            row.last_message_at_ms = row.last_message_at_ms.max(Some(at_ms));
            changed = true;
        }
        if changed {
            self.apply_search_filter();
        }
        changed
    }

    pub(super) fn update_open_title(&mut self, thread_id: ThreadId, title: &str) {
        for row in self
            .open_rows
            .iter_mut()
            .chain(&mut self.new_chat)
            .chain(&mut self.rows)
            .filter(|row| row.thread_id == thread_id)
        {
            title.clone_into(&mut row.title);
        }
    }

    pub(super) fn rename_thread(&mut self, thread_id: ThreadId, name: String) {
        self.update_open_title(thread_id, &name);
        if let Some(row) = self
            .all_rows
            .iter_mut()
            .find(|row| row.thread_id == thread_id)
        {
            row.title = name;
        }
        self.apply_search_filter();
        self.selected = self
            .rows
            .iter()
            .position(|row| row.thread_id == thread_id)
            .unwrap_or_default();
        self.normalize_selection_and_scroll();
    }

    pub(super) fn start_search(&mut self) {
        self.search_active = true;
    }

    pub(super) fn push_search_char(&mut self, ch: char) {
        self.search_query.insert_char(ch);
        self.apply_search_filter();
        self.normalize_selection_and_scroll();
    }

    pub(super) fn insert_search_text(&mut self, text: &str) {
        self.search_query.insert_str(text);
        self.apply_search_filter();
        self.normalize_selection_and_scroll();
    }

    pub(super) fn edit_search(&mut self, action: TextInputAction) -> SessionSearchOutcome {
        if !self.search_query.apply(action) {
            return SessionSearchOutcome::LocalFilterOnly;
        }
        self.apply_search_filter();
        self.normalize_selection_and_scroll();
        if self.search_query.is_empty() {
            SessionSearchOutcome::RefreshList
        } else {
            SessionSearchOutcome::LocalFilterOnly
        }
    }

    pub(super) fn clear_search(&mut self) {
        self.search_query.clear();
        self.search_active = false;
        self.apply_search_filter();
        self.normalize_selection_and_scroll();
    }

    pub(super) fn stop_search(&mut self) {
        self.search_active = false;
    }

    pub(super) fn search_active(&self) -> bool {
        self.search_active
    }

    pub(super) fn toggle_archived(&mut self) {
        self.show_archived = !self.show_archived;
        self.all_rows.clear();
        self.rows.clear();
        self.selected = 0;
        self.scroll_top.set(0);
        self.last_error = None;
        self.loaded = false;
        self.next_cursor = None;
    }

    pub(super) fn show_archived(&self) -> bool {
        self.show_archived
    }

    pub(super) fn start_rename(&mut self) {
        let draft = self
            .selected_title()
            .filter(|title| *title != "untitled thread")
            .unwrap_or_default()
            .to_string();
        self.rename_draft = Some(EditableText::new(draft));
    }

    pub(super) fn cancel_rename(&mut self) {
        self.rename_draft = None;
    }

    pub(super) fn push_rename_char(&mut self, ch: char) {
        if let Some(draft) = &mut self.rename_draft {
            draft.insert_char(ch);
        }
    }

    pub(super) fn insert_rename_text(&mut self, text: &str) {
        if let Some(draft) = &mut self.rename_draft {
            draft.insert_str(text);
        }
    }

    pub(super) fn edit_rename(&mut self, action: TextInputAction) {
        if let Some(draft) = &mut self.rename_draft {
            draft.apply(action);
        }
    }

    pub(super) fn take_rename_draft(&mut self) -> Option<String> {
        self.rename_draft
            .take()
            .map(|draft| draft.into_text().trim().to_string())
    }

    pub(super) fn rename_draft(&self) -> Option<String> {
        self.rename_draft
            .as_ref()
            .map(|draft| draft.text().trim().to_string())
    }

    pub(super) fn renaming(&self) -> bool {
        self.rename_draft.is_some()
    }

    pub(super) fn max_viewport_rows(&self) -> usize {
        if self.show_archived {
            usize::MAX
        } else {
            SESSION_LIST_LIMIT as usize
        }
    }

    pub(super) fn visible_rows(&self) -> usize {
        self.visible_rows.get()
    }

    pub(super) fn row_count(&self) -> usize {
        self.rows.len()
    }

    pub(super) fn needs_viewport_fill(&self) -> bool {
        self.has_more()
            && !self.search_active
            && self.last_error.is_none()
            && self.visible_rows.get() > 0
            && self.visible_rows.get() >= self.rows.len().saturating_sub(self.scroll_top.get())
    }

    pub(super) fn scroll_up(&mut self) {
        self.scroll_top.set(self.scroll_top.get().saturating_sub(1));
        self.move_selection_up();
    }

    pub(super) fn scroll_down(&mut self) -> bool {
        let max_top = self.rows.len().saturating_sub(self.visible_rows.get());
        self.scroll_top
            .set(self.scroll_top.get().saturating_add(1).min(max_top));
        !self.move_selection_down() && self.has_more()
    }

    fn normalize_selection_and_scroll(&mut self) {
        self.selected = self.selected.min(self.rows.len().saturating_sub(1));
        self.keep_selection_visible();
    }

    fn apply_search_filter(&mut self) {
        if let Some(chat) = &self.new_chat
            && self
                .all_rows
                .iter()
                .any(|row| row.thread_id == chat.thread_id)
        {
            self.new_chat = None;
        }
        // Keep the open copy current even when a later refresh or search omits its page.
        for open in &mut self.open_rows {
            if let Some(row) = self
                .all_rows
                .iter_mut()
                .find(|r| r.thread_id == open.thread_id)
            {
                row.last_message_at_ms = row.last_message_at_ms.max(open.last_message_at_ms);
                open.last_message_at_ms = row.last_message_at_ms;
            }
        }
        let query = self.search_query.text().trim();
        self.rows.clear();
        let mut listed = HashSet::new();
        for row in &self.all_rows {
            if listed.insert(row.thread_id) && (query.is_empty() || row.matches_search(query)) {
                self.rows.push(row.clone());
            }
        }
        if !self.show_archived {
            for row in self.open_rows.iter().chain(&self.new_chat) {
                if listed.insert(row.thread_id) && (query.is_empty() || row.matches_search(query)) {
                    self.rows.push(row.clone());
                }
            }
            // Keep the server's order for ties. Unsent drafts follow dated conversations.
            self.rows
                .sort_by_key(|row| std::cmp::Reverse(row.last_message_at_ms));
        }
    }

    fn keep_selection_visible(&self) {
        let visible = self.visible_rows.get();
        if visible > 0 {
            self.scroll_top.set(self.normalized_scroll_top(visible));
        }
    }

    fn normalized_scroll_top(&self, visible_rows: usize) -> usize {
        if self.rows.is_empty() || visible_rows == 0 {
            return 0;
        }

        let max_scroll_top = self.rows.len().saturating_sub(visible_rows);
        let mut scroll_top = self.scroll_top.get().min(max_scroll_top);
        if self.selected < scroll_top {
            scroll_top = self.selected;
        }

        let last_visible = scroll_top.saturating_add(visible_rows).saturating_sub(1);
        if self.selected > last_visible {
            scroll_top = self
                .selected
                .saturating_add(1)
                .saturating_sub(visible_rows)
                .min(max_scroll_top);
        }

        scroll_top
    }

    fn leading_line_count(&self) -> usize {
        1usize
            .saturating_add(usize::from(!self.show_archived))
            .saturating_add(usize::from(
                self.search_active || !self.search_query.is_empty(),
            ))
            .saturating_add(usize::from(self.rename_draft.is_some()))
            .saturating_add(usize::from(
                self.last_error.is_some() || !self.loaded || self.rows.is_empty(),
            ))
    }
}
