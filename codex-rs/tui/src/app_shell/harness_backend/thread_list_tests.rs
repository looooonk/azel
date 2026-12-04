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
            codex_limit: None,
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

#[test]
fn a_cursor_issued_before_page_sizes_were_recorded_still_parses() {
    let cursor = MergedCursor::parse(Some(
        r#"azel2|{"claude_after":null,"codex_after":[80,"codex-b"],"codex":"codex-1","codex_done":false}"#,
    ))
    .unwrap();
    assert_eq!(
        (
            cursor.codex.as_deref(),
            cursor.codex_request_limit(&params(5))
        ),
        (Some("codex-1"), 5)
    );
}

#[test]
fn a_partly_shown_codex_page_keeps_its_size_when_the_caller_changes_theirs() {
    let codex = || {
        page(
            vec![
                thread("codex-b", "openai", 80),
                thread("codex-a", "openai", 80),
            ],
            Some("codex-2"),
        )
    };
    let claude = [thread("claude", CLAUDE_PROVIDER_ID, 90)];
    let first = merge_page(
        &params(2),
        &MergedCursor::default(),
        Some(codex()),
        Some(&claude),
    );
    assert_eq!(ids(&first), vec!["claude", "codex-b"]);
    let cursor = MergedCursor::parse(first.next_cursor.as_deref()).unwrap();
    assert_eq!(cursor.codex_request_limit(&params(5)), 2);

    // A failed lookup must not forget the size either.
    let failed = merge_page(&params(5), &cursor, None, Some(&claude));
    assert_eq!(ids(&failed), Vec::<&str>::new());
    let cursor = MergedCursor::parse(failed.next_cursor.as_deref()).unwrap();
    assert_eq!(cursor.codex_request_limit(&params(5)), 2);

    let second = merge_page(&params(5), &cursor, Some(codex()), Some(&claude));
    assert_eq!(ids(&second), vec!["codex-a"]);
    let cursor = MergedCursor::parse(second.next_cursor.as_deref()).unwrap();
    assert_eq!(
        (
            cursor.codex.as_deref(),
            cursor.codex_request_limit(&params(5))
        ),
        (Some("codex-2"), 5)
    );
}

#[test]
fn a_codex_page_out_of_time_order_hides_no_claude_session() {
    // A rollout-file listing is in file-time order, whatever recency its rows carry.
    let codex = || {
        page(
            vec![
                thread("codex-a", "openai", 100),
                thread("codex-b", "openai", 50),
                thread("codex-c", "openai", 90),
            ],
            Some("codex-2"),
        )
    };
    let claude = [thread("claude", CLAUDE_PROVIDER_ID, 70)];
    let first = merge_page(
        &params(3),
        &MergedCursor::default(),
        Some(codex()),
        Some(&claude),
    );
    assert_eq!(ids(&first), vec!["codex-a", "codex-c", "claude"]);
    let cursor = MergedCursor::parse(first.next_cursor.as_deref()).unwrap();
    let second = merge_page(&params(3), &cursor, Some(codex()), Some(&claude));
    assert_eq!(ids(&second), vec!["codex-b"]);
}

/// Sessions spread over three seconds, so most of them tie, in an order that
/// has nothing to do with their times or IDs.
fn tied_sessions(prefix: &str, provider: &str, count: usize, seed: u64) -> Vec<Thread> {
    let mut state = seed;
    let mut draw = || {
        state = state
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        state >> 33
    };
    (0..count)
        .map(|_| {
            let id = format!("{prefix}-{:08x}", draw());
            thread(&id, provider, 100 + (draw() % 3) as i64)
        })
        .collect()
}

/// How a generated listing is stored and walked.
#[derive(Clone, Copy, Default)]
struct Walk {
    ascending: bool,
    /// The caller asks for a different page size at every step.
    resizes: bool,
    /// One provider's lookup fails at some steps.
    outages: bool,
    /// Codex lists in an order unrelated to the times in its rows.
    unordered: bool,
}

impl Walk {
    /// Follows cursors to the end over 400 generated listings and checks that
    /// each one shows every session exactly once.
    ///
    /// The Codex store pages by position in its own order and is asked for the
    /// size the cursor names, as the backend does. A failed lookup that leaves
    /// nothing to show is an error there, and the caller asks again.
    fn shows_every_session_once(self) {
        for seed in 0..400_u64 {
            let mut codex = tied_sessions("codex", "openai", (seed % 9) as usize, seed);
            if !self.unordered {
                // Stable, so ties stay in an order of their own, as Codex's
                // millisecond order is.
                codex.sort_by_key(|session| session.recency_at);
                if !self.ascending {
                    codex.reverse();
                }
            }
            let claude = tied_sessions(
                "claude",
                CLAUDE_PROVIDER_ID,
                ((seed / 9) % 7) as usize,
                seed + 1_000,
            );
            let mut expected: Vec<String> = codex
                .iter()
                .chain(&claude)
                .map(|session| session.id.clone())
                .collect();
            expected.sort();

            let mut shown = Vec::new();
            let mut cursor = None::<String>;
            let mut ended = false;
            for step in 0..8 * (expected.len() + 2) {
                let size = if self.resizes {
                    seed as usize + step * 3
                } else {
                    seed as usize
                };
                let mut request = params(1 + (size % 5) as u32);
                request.sort_direction = self
                    .ascending
                    .then_some(codex_app_server_protocol::SortDirection::Asc);
                let down = match (self.outages, (seed as usize + step) % 4) {
                    (true, 1) => Some(crate::harness::Harness::Codex),
                    (true, 3) => Some(crate::harness::Harness::ClaudeCode),
                    _ => None,
                };
                let merged = MergedCursor::parse(cursor.as_deref()).unwrap();
                let codex_page = (!merged.codex_done
                    && down != Some(crate::harness::Harness::Codex))
                .then(|| {
                    let start = merged
                        .codex
                        .as_deref()
                        .map_or(0, |position| position.parse().unwrap());
                    let end =
                        (start + merged.codex_request_limit(&request) as usize).min(codex.len());
                    let next = (end < codex.len()).then(|| end.to_string());
                    page(codex[start..end].to_vec(), next.as_deref())
                });
                let claude_rows =
                    (down != Some(crate::harness::Harness::ClaudeCode)).then_some(&claude[..]);
                let response = merge_page(&request, &merged, codex_page, claude_rows);
                if response.data.is_empty() && down.is_some() {
                    continue;
                }
                assert!(
                    response.data.len() <= request.limit.unwrap() as usize,
                    "seed {seed}, step {step}: {} rows",
                    response.data.len()
                );
                shown.extend(response.data.into_iter().map(|session| session.id));
                match response.next_cursor {
                    Some(next) => cursor = Some(next),
                    None => {
                        ended = true;
                        break;
                    }
                }
            }
            assert!(ended, "seed {seed}: the listing did not end: {shown:?}");
            shown.sort();
            assert_eq!(shown, expected, "seed {seed}");
        }
    }
}

#[test]
fn every_session_appears_exactly_once_when_timestamps_tie() {
    Walk::default().shows_every_session_once();
    Walk {
        ascending: true,
        ..Walk::default()
    }
    .shows_every_session_once();
}

#[test]
fn a_page_size_that_changes_between_requests_loses_no_session() {
    for ascending in [false, true] {
        Walk {
            ascending,
            resizes: true,
            ..Walk::default()
        }
        .shows_every_session_once();
    }
}

#[test]
fn a_failed_lookup_delays_sessions_without_losing_any() {
    for (ascending, resizes) in [(false, false), (true, false), (false, true), (true, true)] {
        Walk {
            ascending,
            resizes,
            outages: true,
            ..Walk::default()
        }
        .shows_every_session_once();
    }
}

#[test]
fn codex_rows_out_of_time_order_lose_no_session() {
    for (ascending, outages) in [(false, false), (true, false), (false, true), (true, true)] {
        Walk {
            ascending,
            resizes: true,
            outages,
            unordered: true,
        }
        .shows_every_session_once();
    }
}
