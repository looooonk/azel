use super::super::thread_fixtures::ids;
use super::super::thread_fixtures::page;
use super::super::thread_fixtures::params;
use super::super::thread_fixtures::thread;
use super::*;
use crate::app_shell::sessions::SESSION_LIST_LIMIT;
use azel_antigravity_bridge::ANTIGRAVITY_PROVIDER_ID;
use azel_claude_bridge::CLAUDE_PROVIDER_ID;
use pretty_assertions::assert_eq;

fn from_providers(providers: &[&str]) -> ThreadListParams {
    let mut params = params(10);
    params.model_providers = Some(providers.iter().map(ToString::to_string).collect());
    params
}

/// The page a listing asks Codex for, if it asks for one.
fn codex_request(params: &ThreadListParams) -> Option<ThreadListParams> {
    codex_lookup(params).expect("a readable cursor").1
}

/// A cursor issued after Codex ran out of sessions and Claude Code had not.
fn cursor_past_codex() -> Option<String> {
    let claude = ["a", "b"].map(|id| thread(id, CLAUDE_PROVIDER_ID, 10));
    let start = MergedCursor::parse(/*cursor*/ None).expect("an empty cursor");
    let first = merge_page(
        &params(1),
        &start,
        Some(page(Vec::new(), /*next*/ None)),
        Some(&claude),
        Some(&[]),
    );
    assert!(first.next_cursor.is_some());
    first.next_cursor
}

#[test]
fn a_codex_only_listing_reaches_codex_unchanged() {
    let mut codex_only = from_providers(&["openai"]);
    codex_only.cursor = Some("codex-cursor".to_string());
    codex_only.limit = None;
    assert_eq!(codex_request(&codex_only), Some(codex_only.clone()));
}

#[test]
fn a_combined_listing_always_names_its_codex_page_size() {
    let mut combined = params(10);
    combined.cursor = Some("codex-cursor".to_string());
    assert_eq!(codex_request(&combined), Some(combined.clone()));

    combined.limit = None;
    let sized = ThreadListParams {
        limit: Some(SESSION_LIST_LIMIT),
        ..combined.clone()
    };
    assert_eq!(codex_request(&combined), Some(sized));
}

#[test]
fn codex_is_not_asked_for_bridged_only_listings_or_after_it_ran_out() {
    let bridged_only = from_providers(&[CLAUDE_PROVIDER_ID, ANTIGRAVITY_PROVIDER_ID]);
    let mut finished = params(10);
    finished.cursor = cursor_past_codex();
    // A cursor from a combined listing does not fit a Codex-only one.
    let mut other_filter = from_providers(&["openai"]);
    other_filter.cursor = cursor_past_codex();
    assert_eq!(
        [&bridged_only, &finished, &other_filter].map(codex_request),
        [None, None, None]
    );
}

#[test]
fn a_bridged_only_listing_with_a_thread_filter_still_goes_to_codex() {
    let mut children = from_providers(&[CLAUDE_PROVIDER_ID]);
    children.parent_thread_id = Some("parent".to_string());
    assert_eq!(codex_request(&children), Some(children.clone()));
}

#[test]
fn an_unreadable_combined_cursor_is_an_error() {
    let mut broken = params(10);
    broken.cursor = Some("azel2|{".to_string());
    assert!(codex_lookup(&broken).is_err());
}

#[test]
fn a_failed_lookup_fails_the_page_only_when_nothing_else_can_be_shown() {
    let request = params(10);
    let start = MergedCursor::parse(/*cursor*/ None).expect("an empty cursor");
    let codex_row = || page(vec![thread("codex", "openai", 10)], /*next*/ None);
    let claude_row = || vec![thread("claude", CLAUDE_PROVIDER_ID, 20)];
    let codex_error = || Err(eyre!("codex failed"));
    let bridged_error = || Err(eyre!("claude failed"));
    let shown = |codex, bridged| {
        combine(&request, &start, codex, bridged, Some(Vec::new()))
            .map(|page| ids(&page).join(" "))
            .map_err(|error| error.to_string())
    };
    assert_eq!(
        [
            shown(Ok(Some(codex_row())), Ok(claude_row())),
            shown(codex_error(), Ok(claude_row())),
            shown(codex_error(), Ok(Vec::new())),
            shown(Ok(Some(codex_row())), bridged_error()),
            shown(Ok(Some(page(Vec::new(), /*next*/ None))), bridged_error()),
            shown(Ok(None), bridged_error()),
            shown(codex_error(), bridged_error()),
        ],
        [
            Ok("claude codex".to_string()),
            Ok("claude".to_string()),
            Err("codex failed".to_string()),
            Ok("codex".to_string()),
            Err("claude failed".to_string()),
            Err("claude failed".to_string()),
            Err("codex failed".to_string()),
        ]
    );
}

#[test]
fn a_harness_that_failed_is_asked_again_for_the_next_page() {
    let mut request = params(10);
    let start = MergedCursor::parse(/*cursor*/ None).expect("an empty cursor");
    let without_codex = combine(
        &request,
        &start,
        Err(eyre!("codex failed")),
        Ok(vec![thread("claude", CLAUDE_PROVIDER_ID, 20)]),
        Some(Vec::new()),
    )
    .expect("the Claude Code sessions");
    request.cursor = without_codex.next_cursor;
    let retried = ThreadListParams {
        cursor: None,
        ..request.clone()
    };
    assert_eq!(codex_request(&request), Some(retried));
}

#[test]
fn bridged_sessions_are_narrowed_by_id_project_and_folder() {
    let mut in_project = thread("in-project", CLAUDE_PROVIDER_ID, 10);
    in_project.project_id = Some("project".to_string());
    let threads = vec![in_project, thread("loose", CLAUDE_PROVIDER_ID, 20)];
    let kept = |narrow: fn(&mut ThreadListParams)| {
        let mut request = params(10);
        narrow(&mut request);
        filter_bridged(&request, threads.clone())
            .into_iter()
            .map(|thread| thread.id)
            .collect::<Vec<_>>()
            .join(" ")
    };
    assert_eq!(
        [
            kept(|_| {}),
            kept(|request| request.included_thread_ids = Some(Vec::new())),
            // An exclusion wins over an inclusion.
            kept(|request| {
                request.included_thread_ids = Some(vec!["loose".into(), "in-project".into()]);
                request.excluded_thread_ids = Some(vec!["loose".into()]);
            }),
            // `null` asks for sessions outside every project.
            kept(|request| request.project_id = Some(None)),
            kept(|request| request.project_id = Some(Some("project".into()))),
            kept(|request| request.cwd = Some(ThreadListCwdFilter::One("/work".into()))),
            kept(|request| request.cwd = Some(ThreadListCwdFilter::Many(Vec::new()))),
        ],
        [
            "in-project loose",
            "",
            "in-project",
            "loose",
            "in-project",
            "in-project loose",
            "",
        ]
    );
}

#[test]
fn a_claude_timeout_keeps_antigravity_visible_and_allows_claude_to_catch_up() {
    let request = params(2);
    let antigravity = || Some(vec![thread("agy", ANTIGRAVITY_PROVIDER_ID, 20)]);
    let first = combine(
        &request,
        &MergedCursor::default(),
        Ok(Some(page(vec![thread("codex", "openai", 10)], None))),
        Err(eyre!("claude timed out")),
        antigravity(),
    )
    .unwrap();
    assert_eq!(ids(&first), ["agy", "codex"]);
    let cursor = MergedCursor::parse(first.next_cursor.as_deref()).unwrap();
    let second = combine(
        &request,
        &cursor,
        Ok(None),
        Ok(vec![thread("claude", CLAUDE_PROVIDER_ID, 30)]),
        antigravity(),
    )
    .unwrap();
    assert_eq!(
        (ids(&second), second.next_cursor.as_deref()),
        (vec!["claude"], None)
    );
}

#[test]
fn a_final_page_outage_keeps_known_antigravity_rows_reachable() {
    let antigravity = || {
        Some(vec![
            thread("first", ANTIGRAVITY_PROVIDER_ID, 100),
            thread("second", ANTIGRAVITY_PROVIDER_ID, 90),
            thread("last", ANTIGRAVITY_PROVIDER_ID, 80),
        ])
    };
    let request = params(2);
    let first = combine(
        &request,
        &MergedCursor::default(),
        Ok(Some(page(Vec::new(), None))),
        Ok(Vec::new()),
        antigravity(),
    )
    .unwrap();
    assert_eq!(ids(&first), ["first", "second"]);
    let cursor = MergedCursor::parse(first.next_cursor.as_deref()).unwrap();

    // A failed append keeps the dashboard's current cursor for a retry.
    let empty = combine(&request, &cursor, Ok(None), Ok(Vec::new()), None);
    assert!(empty.is_err());

    // If another provider can answer, keep its rows and a continuation.
    let claude = || Ok(vec![thread("claude", CLAUDE_PROVIDER_ID, 70)]);
    let partial = combine(&request, &cursor, Ok(None), claude(), None).unwrap();
    assert_eq!(ids(&partial), ["claude"]);
    assert!(partial.next_cursor.is_some());
    let cursor = MergedCursor::parse(partial.next_cursor.as_deref()).unwrap();
    let last = combine(&request, &cursor, Ok(None), claude(), antigravity()).unwrap();
    assert_eq!(
        (ids(&last), last.next_cursor.as_deref()),
        (vec!["last"], None)
    );
}

#[test]
fn missing_antigravity_does_not_create_an_empty_followup_page() {
    let last = combine(
        &params(2),
        &MergedCursor::default(),
        Ok(Some(page(vec![thread("codex", "openai", 10)], None))),
        Ok(vec![thread("claude", CLAUDE_PROVIDER_ID, 20)]),
        None,
    )
    .unwrap();
    assert_eq!(
        (ids(&last), last.next_cursor.as_deref()),
        (vec!["claude", "codex"], None)
    );
}

#[test]
fn late_antigravity_results_are_not_skipped_by_the_claude_position() {
    let request = params(1);
    let claude = || Ok(vec![thread("claude", CLAUDE_PROVIDER_ID, 20)]);
    let first = combine(
        &request,
        &MergedCursor::default(),
        Ok(Some(page(vec![thread("codex", "openai", 10)], None))),
        claude(),
        None,
    )
    .unwrap();
    assert_eq!(ids(&first), ["claude"]);
    let cursor = MergedCursor::parse(first.next_cursor.as_deref()).unwrap();
    let second = combine(
        &params(2),
        &cursor,
        Ok(Some(page(vec![thread("codex", "openai", 10)], None))),
        claude(),
        Some(vec![thread("agy", ANTIGRAVITY_PROVIDER_ID, 30)]),
    )
    .unwrap();
    assert_eq!(
        (ids(&second), second.next_cursor.as_deref()),
        (vec!["agy", "codex"], None)
    );
}

#[test]
fn antigravity_can_supply_a_page_by_itself_during_both_other_outages() {
    let first = combine(
        &params(2),
        &MergedCursor::default(),
        Err(eyre!("codex timed out")),
        Err(eyre!("claude timed out")),
        Some(vec![thread("agy", ANTIGRAVITY_PROVIDER_ID, 10)]),
    )
    .unwrap();
    assert_eq!(ids(&first), ["agy"]);
    assert!(first.next_cursor.is_some());
}
