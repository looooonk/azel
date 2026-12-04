use super::*;
use pretty_assertions::assert_eq;

fn thread(id: &str, provider: &str, recency: i64) -> Thread {
    let cwd =
        codex_utils_absolute_path::AbsolutePathBuf::try_from(std::path::PathBuf::from("/work"))
            .expect("absolute path");
    let mut thread = azel_claude_bridge_test_thread(id, cwd, recency);
    thread.model_provider = provider.to_string();
    thread
}

/// Claude Code's thread shape, which also serves as a stand-in Codex thread.
fn azel_claude_bridge_test_thread(
    id: &str,
    cwd: codex_utils_absolute_path::AbsolutePathBuf,
    recency: i64,
) -> Thread {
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
        "createdAt": recency,
        "updatedAt": recency,
        "recencyAt": recency,
        "status": {"type": "notLoaded"},
        "path": null,
        "cwd": cwd,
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

fn params(limit: u32) -> ThreadListParams {
    serde_json::from_value(serde_json::json!({"limit": limit})).expect("list params")
}

fn page(threads: Vec<Thread>, next: Option<&str>) -> ThreadListResponse {
    ThreadListResponse {
        data: threads,
        read_states: None,
        next_cursor: next.map(str::to_string),
        backwards_cursor: None,
    }
}

fn ids(response: &ThreadListResponse) -> Vec<&str> {
    response
        .data
        .iter()
        .map(|thread| thread.id.as_str())
        .collect()
}

#[test]
fn claude_sessions_interleave_with_a_codex_page_by_recency() {
    let claude = vec![
        thread("claude-new", CLAUDE_PROVIDER_ID, 90),
        thread("claude-mid", CLAUDE_PROVIDER_ID, 50),
        thread("claude-old", CLAUDE_PROVIDER_ID, 10),
    ];
    let codex = page(
        vec![
            thread("codex-a", "openai", 80),
            thread("codex-b", "openai", 40),
        ],
        Some("codex-2"),
    );
    let first = merge_page(
        &params(2),
        &MergedCursor::parse(None).unwrap(),
        Some(codex),
        Some(&claude),
    );
    assert_eq!(ids(&first), vec!["claude-new", "codex-a"]);
    let cursor = MergedCursor::parse(first.next_cursor.as_deref()).unwrap();
    // The partial Codex page is fetched again. A new Claude session before
    // the boundary must neither repeat an old row nor displace the next row.
    let mut claude = claude;
    claude.insert(0, thread("inserted", CLAUDE_PROVIDER_ID, 100));
    let second = merge_page(
        &params(2),
        &cursor,
        Some(page(
            vec![
                thread("codex-a", "openai", 80),
                thread("codex-b", "openai", 40),
            ],
            Some("codex-2"),
        )),
        Some(&claude),
    );
    assert_eq!(ids(&second), vec!["claude-mid", "codex-b"]);
    let cursor = MergedCursor::parse(second.next_cursor.as_deref()).unwrap();
    assert_eq!(cursor.codex.as_deref(), Some("codex-2"));
    let last = merge_page(
        &params(2),
        &cursor,
        Some(page(vec![thread("codex-c", "openai", 5)], None)),
        Some(&claude),
    );
    assert_eq!(
        (ids(&last), last.next_cursor.clone()),
        (vec!["claude-old", "codex-c"], None)
    );
}

#[test]
fn claude_sessions_page_on_after_codex_runs_out() {
    let claude: Vec<Thread> = (0..3)
        .map(|index| thread(&format!("claude-{index}"), CLAUDE_PROVIDER_ID, 30 - index))
        .collect();
    let first = merge_page(
        &params(2),
        &MergedCursor::parse(None).unwrap(),
        Some(page(Vec::new(), None)),
        Some(&claude),
    );
    assert_eq!(ids(&first), vec!["claude-0", "claude-1"]);
    let cursor = MergedCursor::parse(first.next_cursor.as_deref()).unwrap();
    assert!(cursor.codex_done);
    let rest = merge_page(&params(2), &cursor, None, Some(&claude));
    assert_eq!(
        (ids(&rest), rest.next_cursor.clone()),
        (vec!["claude-2"], None)
    );
}

#[test]
fn codex_only_listings_leave_claude_sessions_out() {
    let mut codex_only = params(10);
    codex_only.model_providers = Some(vec!["openai".to_string()]);
    let mut children = params(10);
    children.parent_thread_id = Some("parent".to_string());
    assert_eq!(
        [
            includes_claude(&params(10)),
            includes_claude(&codex_only),
            includes_claude(&children)
        ],
        [true, false, false]
    );
}

#[test]
fn a_plain_codex_cursor_passes_through() {
    assert_eq!(
        MergedCursor::parse(Some("codex-cursor")).unwrap(),
        MergedCursor {
            claude_after: None,
            codex_after: None,
            codex: Some("codex-cursor".to_string()),
            codex_done: false,
        }
    );
}

#[test]
fn a_temporarily_unavailable_provider_can_rejoin_the_next_page() {
    let claude = [thread("claude", CLAUDE_PROVIDER_ID, 8)];
    let first = merge_page(&params(1), &MergedCursor::default(), None, Some(&claude));
    assert_eq!(ids(&first), vec!["claude"]);
    let cursor = MergedCursor::parse(first.next_cursor.as_deref()).unwrap();
    let recovered = merge_page(
        &params(1),
        &cursor,
        Some(page(vec![thread("codex", "openai", 12)], None)),
        Some(&claude),
    );
    assert_eq!(
        (ids(&recovered), recovered.next_cursor.as_deref()),
        (vec!["codex"], None)
    );

    let first = merge_page(
        &params(1),
        &MergedCursor::default(),
        Some(page(vec![thread("codex", "openai", 4)], None)),
        None,
    );
    let cursor = MergedCursor::parse(first.next_cursor.as_deref()).unwrap();
    let recovered = merge_page(&params(1), &cursor, None, Some(&claude));
    assert_eq!(
        (ids(&recovered), recovered.next_cursor.as_deref()),
        (vec!["claude"], None)
    );
}

#[test]
fn malformed_merged_cursor_is_an_error() {
    assert!(MergedCursor::parse(Some("azel2|bad")).is_err());
}

/// Sessions spread over three seconds, so most of them tie. `seed` decides the
/// IDs and the order of the ties, the way Codex's millisecond ordering would.
fn tied_sessions(prefix: &str, provider: &str, count: usize, seed: u64) -> Vec<Thread> {
    let mut state = seed;
    let mut draw = || {
        state = state
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        state >> 33
    };
    let mut sessions: Vec<Thread> = (0..count)
        .map(|_| {
            let id = format!("{prefix}-{:08x}", draw());
            thread(&id, provider, 100 + (draw() % 3) as i64)
        })
        .collect();
    sessions.sort_by_key(|session| std::cmp::Reverse(session.recency_at));
    sessions
}

/// Follows cursors to the end with one page size, as the dashboard does. The
/// Codex store pages by position in its own order.
fn page_through(codex: &[Thread], claude: &[Thread], limit: u32) -> Vec<String> {
    let mut shown = Vec::new();
    let mut cursor = None::<String>;
    for _ in 0..(codex.len() + claude.len() + 2) * 2 {
        let merged = MergedCursor::parse(cursor.as_deref()).unwrap();
        let codex_page = (!merged.codex_done).then(|| {
            let start = merged
                .codex
                .as_deref()
                .map_or(0, |position| position.parse().unwrap());
            let end = (start + limit as usize).min(codex.len());
            let next = (end < codex.len()).then(|| end.to_string());
            page(codex[start..end].to_vec(), next.as_deref())
        });
        let response = merge_page(&params(limit), &merged, codex_page, Some(claude));
        shown.extend(response.data.into_iter().map(|session| session.id));
        match response.next_cursor {
            Some(next) => cursor = Some(next),
            None => return shown,
        }
    }
    panic!("the listing did not end: {shown:?}");
}

#[test]
fn every_session_appears_exactly_once_when_timestamps_tie() {
    for seed in 0..400_u64 {
        let codex = tied_sessions("codex", "openai", (seed % 9) as usize, seed);
        let mut claude = tied_sessions(
            "claude",
            CLAUDE_PROVIDER_ID,
            ((seed / 9) % 7) as usize,
            seed + 1_000,
        );
        // The bridge lists by recency, then ascending ID.
        claude.sort_by(|a, b| b.recency_at.cmp(&a.recency_at).then(a.id.cmp(&b.id)));
        let limit = 1 + (seed % 5) as u32;

        let mut shown = page_through(&codex, &claude, limit);
        shown.sort();
        let mut expected: Vec<String> = codex
            .iter()
            .chain(&claude)
            .map(|session| session.id.clone())
            .collect();
        expected.sort();
        assert_eq!(shown, expected, "seed {seed}, limit {limit}");
    }
}
