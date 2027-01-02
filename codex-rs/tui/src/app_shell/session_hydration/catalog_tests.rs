use super::*;
use codex_app_server_protocol::Thread;
use pretty_assertions::assert_eq;
use std::future::pending;
use std::future::ready;
use std::time::Duration;

fn thread_id(suffix: &str) -> ThreadId {
    ThreadId::from_string(&format!("01900000-0000-7000-8000-{suffix:0>12}"))
        .expect("valid thread ID")
}

fn thread(id: ThreadId) -> Thread {
    serde_json::from_value(serde_json::json!({
        "id": id,
        "sessionId": id,
        "forkedFromId": null,
        "parentThreadId": null,
        "preview": "",
        "ephemeral": false,
        "projectId": null,
        "modelProvider": "openai",
        "model": null,
        "reasoningEffort": null,
        "createdAt": 100,
        "updatedAt": 100,
        "recencyAt": 100,
        "status": {"type": "notLoaded"},
        "path": null,
        "cwd": "/work",
        "cliVersion": "",
        "originator": null,
        "source": "cli",
        "threadSource": null,
        "agentNickname": null,
        "agentRole": null,
        "gitInfo": null,
        "name": null,
        "turns": [],
    }))
    .expect("a thread")
}

fn page(ids: &[ThreadId]) -> LookupResult<ThreadListResponse> {
    Ok(ThreadListResponse {
        data: ids.iter().copied().map(thread).collect(),
        next_cursor: None,
        backwards_cursor: None,
        read_states: None,
    })
}

fn load(
    shell: &mut ShellState,
    load: SessionListLoad,
    result: LookupResult<ThreadListResponse>,
) -> bool {
    let revision = shell.begin_session_list_refresh();
    shell.finish_session_list_refresh(revision, load, result)
}

/// A list whose last row is selected and has asked for the next page.
fn shell_awaiting_next_page() -> ShellState {
    let mut shell = ShellState::snapshot_fixture();
    assert!(load(
        &mut shell,
        SessionListLoad::Replace,
        page(&[thread_id("1"), thread_id("2")])
    ));
    shell.session_list.move_selection_down();
    shell.session_hydration.catalog.advance_on_append_from =
        shell.session_list.selected_thread_id();
    shell
}

#[test]
fn next_page_moves_the_selection_that_asked_for_it() {
    let mut shell = shell_awaiting_next_page();

    assert!(load(
        &mut shell,
        SessionListLoad::Append,
        page(&[thread_id("3")])
    ));

    assert_eq!(
        shell.session_list.selected_thread_id(),
        Some(thread_id("3"))
    );
}

#[test]
fn next_page_leaves_a_selection_that_has_moved_since() {
    let mut shell = shell_awaiting_next_page();
    shell.session_list.move_selection_up();

    assert!(load(
        &mut shell,
        SessionListLoad::Append,
        page(&[thread_id("3")])
    ));

    assert_eq!(
        shell.session_list.selected_thread_id(),
        Some(thread_id("1"))
    );
}

#[test]
fn a_failed_next_page_does_not_move_the_selection_later() {
    let mut shell = shell_awaiting_next_page();

    assert!(load(
        &mut shell,
        SessionListLoad::Append,
        Err("server offline".to_string())
    ));
    assert!(load(
        &mut shell,
        SessionListLoad::Append,
        page(&[thread_id("3")])
    ));

    assert_eq!(
        shell.session_list.selected_thread_id(),
        Some(thread_id("2"))
    );
}

#[tokio::test]
async fn invalidating_the_list_rejects_the_refresh_under_way() {
    let mut shell = ShellState::snapshot_fixture();
    let revision = shell.begin_session_list_refresh();
    let scope = shell.lookup_scope();
    shell
        .session_hydration
        .catalog
        .lookup
        .start(scope, pending());

    shell.invalidate_session_list_refresh();

    assert!(!shell.session_hydration.catalog.is_running());
    assert!(!shell.finish_session_list_refresh(
        revision,
        SessionListLoad::Replace,
        page(&[thread_id("1")])
    ));
    assert_eq!(shell.session_list.selected_thread_id(), None);
}

#[tokio::test]
async fn list_answer_applies_after_another_session_takes_focus() {
    let mut shell = ShellState::snapshot_fixture();
    shell.begin_session_list_refresh();
    let scope = shell.lookup_scope();
    shell.session_hydration.catalog.lookup.start(
        scope,
        ready(SessionListPage {
            load: SessionListLoad::Replace,
            result: page(&[thread_id("1")]),
        }),
    );
    shell.thread_id = thread_id("2");
    assert_ne!(shell.lookup_scope(), scope);

    tokio::time::timeout(Duration::from_secs(/*secs*/ 1), async {
        while !shell.poll_session_list().await {
            tokio::task::yield_now().await;
        }
    })
    .await
    .expect("the list answer should apply");

    assert_eq!(
        shell.session_list.selected_thread_id(),
        Some(thread_id("1"))
    );
}
