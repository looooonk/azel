use super::super::thread_fixtures::ids;
use super::super::thread_fixtures::page;
use super::super::thread_fixtures::params;
use super::super::thread_fixtures::thread;
use super::*;
use pretty_assertions::assert_eq;
use std::collections::HashSet;

fn merge_codex_and_claude(
    params: &ThreadListParams,
    cursor: &MergedCursor,
    codex: Option<ThreadListResponse>,
    claude: Option<&[Thread]>,
) -> ThreadListResponse {
    merge_page(params, cursor, codex, claude, Some(&[]))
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
    let first = merge_codex_and_claude(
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
    let second = merge_codex_and_claude(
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
    let last = merge_codex_and_claude(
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
    let first = merge_codex_and_claude(
        &params(2),
        &MergedCursor::parse(None).unwrap(),
        Some(page(Vec::new(), None)),
        Some(&claude),
    );
    assert_eq!(ids(&first), vec!["claude-0", "claude-1"]);
    let cursor = MergedCursor::parse(first.next_cursor.as_deref()).unwrap();
    assert!(cursor.codex_done);
    let rest = merge_codex_and_claude(&params(2), &cursor, None, Some(&claude));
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
fn bridged_listings_include_only_the_harnesses_they_name() {
    let mut antigravity_only = params(10);
    antigravity_only.model_providers = Some(vec![ANTIGRAVITY_PROVIDER_ID.to_string()]);
    let mut bridged = params(10);
    bridged.model_providers = Some(vec![
        CLAUDE_PROVIDER_ID.to_string(),
        ANTIGRAVITY_PROVIDER_ID.to_string(),
    ]);
    let mut mixed = params(10);
    mixed.model_providers = Some(vec![
        "openai".to_string(),
        ANTIGRAVITY_PROVIDER_ID.to_string(),
    ]);
    assert_eq!(
        [&params(10), &antigravity_only, &bridged, &mixed].map(|params| (
            includes_claude(params),
            includes_antigravity(params),
            only_bridged(params),
        )),
        [
            (true, true, false),
            (false, true, true),
            (true, true, true),
            (false, true, false),
        ]
    );
}

#[test]
fn a_plain_codex_cursor_passes_through() {
    assert_eq!(
        MergedCursor::parse(Some("codex-cursor")).unwrap(),
        MergedCursor {
            codex: Some("codex-cursor".to_string()),
            ..MergedCursor::default()
        }
    );
}

#[test]
fn a_temporarily_unavailable_provider_can_rejoin_the_next_page() {
    let claude = [thread("claude", CLAUDE_PROVIDER_ID, 8)];
    let first = merge_codex_and_claude(&params(1), &MergedCursor::default(), None, Some(&claude));
    assert_eq!(ids(&first), vec!["claude"]);
    let cursor = MergedCursor::parse(first.next_cursor.as_deref()).unwrap();
    let recovered = merge_codex_and_claude(
        &params(1),
        &cursor,
        Some(page(vec![thread("codex", "openai", 12)], None)),
        Some(&claude),
    );
    assert_eq!(
        (ids(&recovered), recovered.next_cursor.as_deref()),
        (vec!["codex"], None)
    );

    let first = merge_codex_and_claude(
        &params(1),
        &MergedCursor::default(),
        Some(page(vec![thread("codex", "openai", 4)], None)),
        None,
    );
    let cursor = MergedCursor::parse(first.next_cursor.as_deref()).unwrap();
    let recovered = merge_codex_and_claude(&params(1), &cursor, None, Some(&claude));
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
fn older_cursors_apply_the_shared_boundary_to_both_bridges() {
    let cursor = MergedCursor::parse(Some(
        r#"azel2|{"claude_after":[80,"seen"],"codex_done":true}"#,
    ))
    .unwrap();
    let claude = [
        thread("seen", CLAUDE_PROVIDER_ID, 80),
        thread("earlier", CLAUDE_PROVIDER_ID, 80),
    ];
    let antigravity = [
        thread("newer", ANTIGRAVITY_PROVIDER_ID, 90),
        thread("older", ANTIGRAVITY_PROVIDER_ID, 75),
    ];
    let last = merge_page(
        &params(10),
        &cursor,
        None,
        Some(&claude),
        Some(&antigravity),
    );
    assert_eq!(
        (ids(&last), last.next_cursor.as_deref()),
        (vec!["earlier", "older"], None)
    );
}

#[test]
fn a_cursor_issued_before_shown_rows_were_recorded_is_still_followed() {
    let cursor = MergedCursor::parse(Some(
        r#"azel2|{"claude_after":[80,"codex-b"],"codex_after":[80,"codex-b"],"codex":"codex-1","codex_done":false}"#,
    ))
    .unwrap();
    assert_eq!(
        (
            cursor.codex.as_deref(),
            cursor.codex_request_limit(&params(3))
        ),
        (Some("codex-1"), 3)
    );
    let codex = || {
        page(
            vec![
                thread("codex-b", "openai", 80),
                thread("codex-a", "openai", 80),
                thread("codex-0", "openai", 70),
            ],
            Some("codex-2"),
        )
    };
    let claude = [
        thread("claude-x", CLAUDE_PROVIDER_ID, 75),
        thread("claude-y", CLAUDE_PROVIDER_ID, 72),
    ];

    // A failed lookup keeps the old mark of what was shown.
    let failed = merge_codex_and_claude(&params(3), &cursor, None, Some(&[]));
    assert_eq!(ids(&failed), Vec::<&str>::new());
    let cursor = MergedCursor::parse(failed.next_cursor.as_deref()).unwrap();

    let first = merge_codex_and_claude(&params(3), &cursor, Some(codex()), Some(&claude));
    assert_eq!(ids(&first), vec!["codex-a", "claude-x", "claude-y"]);
    let cursor = MergedCursor::parse(first.next_cursor.as_deref()).unwrap();
    let second = merge_codex_and_claude(&params(3), &cursor, Some(codex()), Some(&claude));
    assert_eq!(ids(&second), vec!["codex-0"]);
    let cursor = MergedCursor::parse(second.next_cursor.as_deref()).unwrap();
    assert_eq!(cursor.codex.as_deref(), Some("codex-2"));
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
    let first = merge_codex_and_claude(
        &params(2),
        &MergedCursor::default(),
        Some(codex()),
        Some(&claude),
    );
    assert_eq!(ids(&first), vec!["claude", "codex-b"]);
    let cursor = MergedCursor::parse(first.next_cursor.as_deref()).unwrap();
    assert_eq!(cursor.codex_request_limit(&params(5)), 2);

    // A failed lookup must forget neither the size nor the rows shown.
    let failed = merge_codex_and_claude(&params(5), &cursor, None, Some(&claude));
    assert_eq!(ids(&failed), Vec::<&str>::new());
    let cursor = MergedCursor::parse(failed.next_cursor.as_deref()).unwrap();
    assert_eq!(cursor.codex_request_limit(&params(5)), 2);

    let second = merge_codex_and_claude(&params(5), &cursor, Some(codex()), Some(&claude));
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
    let first = merge_codex_and_claude(
        &params(3),
        &MergedCursor::default(),
        Some(codex()),
        Some(&claude),
    );
    assert_eq!(ids(&first), vec!["codex-a", "codex-c", "claude"]);
    let cursor = MergedCursor::parse(first.next_cursor.as_deref()).unwrap();
    let second = merge_codex_and_claude(&params(3), &cursor, Some(codex()), Some(&claude));
    assert_eq!(ids(&second), vec!["codex-b"]);
}

#[test]
fn sessions_that_refill_a_partly_shown_codex_page_are_shown() {
    let claude = [
        thread("claude-1", CLAUDE_PROVIDER_ID, 90),
        thread("claude-2", CLAUDE_PROVIDER_ID, 75),
    ];
    let first = merge_codex_and_claude(
        &params(2),
        &MergedCursor::default(),
        Some(page(
            vec![
                thread("codex-b", "openai", 80),
                thread("codex-a", "openai", 80),
            ],
            Some("page-2"),
        )),
        Some(&claude),
    );
    assert_eq!(ids(&first), vec!["claude-1", "codex-b"]);
    let cursor = MergedCursor::parse(first.next_cursor.as_deref()).unwrap();
    assert_eq!(cursor.codex_request_limit(&params(1)), 2);
    assert_eq!(cursor.codex_shown, vec!["codex-b"]);

    // codex-b is archived. codex-c takes the free place, in the same second as
    // codex-b and ahead of it by ID.
    let second = merge_codex_and_claude(
        &params(1),
        &cursor,
        Some(page(
            vec![
                thread("codex-a", "openai", 80),
                thread("codex-c", "openai", 80),
            ],
            Some("page-3"),
        )),
        Some(&claude),
    );
    assert_eq!(ids(&second), vec!["codex-c"]);
    let cursor = MergedCursor::parse(second.next_cursor.as_deref()).unwrap();
    assert_eq!(
        (
            cursor.codex.as_deref(),
            cursor.codex_request_limit(&params(2))
        ),
        (None, 2)
    );
    // Only rows still on the page are remembered.
    assert_eq!(cursor.codex_shown, vec!["codex-c"]);

    // codex-a is archived before it was shown, and codex-d takes its place.
    let third = merge_codex_and_claude(
        &params(2),
        &cursor,
        Some(page(
            vec![
                thread("codex-c", "openai", 80),
                thread("codex-d", "openai", 75),
            ],
            Some("page-4"),
        )),
        Some(&claude),
    );
    assert_eq!(ids(&third), vec!["codex-d", "claude-2"]);
    let cursor = MergedCursor::parse(third.next_cursor.as_deref()).unwrap();
    assert_eq!(cursor.codex.as_deref(), Some("page-4"));
}

#[test]
fn a_session_entering_an_out_of_order_codex_page_is_shown() {
    let claude = [thread("claude", CLAUDE_PROVIDER_ID, 95)];
    let first = merge_codex_and_claude(
        &params(3),
        &MergedCursor::default(),
        Some(page(
            vec![
                thread("codex-a", "openai", 100),
                thread("codex-b", "openai", 50),
                thread("codex-c", "openai", 90),
            ],
            Some("page-2"),
        )),
        Some(&claude),
    );
    assert_eq!(ids(&first), vec!["codex-a", "claude", "codex-c"]);
    let cursor = MergedCursor::parse(first.next_cursor.as_deref()).unwrap();

    // codex-a is deleted. codex-d takes the free place with a time before the
    // last Codex row shown, without tying with it.
    let second = merge_codex_and_claude(
        &params(3),
        &cursor,
        Some(page(
            vec![
                thread("codex-b", "openai", 50),
                thread("codex-c", "openai", 90),
                thread("codex-d", "openai", 95),
            ],
            Some("page-3"),
        )),
        Some(&claude),
    );
    assert_eq!(ids(&second), vec!["codex-d", "codex-b"]);
    let cursor = MergedCursor::parse(second.next_cursor.as_deref()).unwrap();
    assert_eq!(cursor.codex.as_deref(), Some("page-3"));
}

#[test]
fn a_session_pushed_onto_the_next_page_repeats_and_the_dashboard_lists_it_once() {
    // The dashboard only lists sessions whose IDs are thread IDs.
    let id = |n: u8| format!("01900000-0000-7000-8000-0000000000{n:02x}");
    let (older, shown_first, new, claude_id) = (id(0x0a), id(0x0b), id(0x0f), id(0x0c));
    let claude = [thread(&claude_id, CLAUDE_PROVIDER_ID, 90)];
    let first = merge_codex_and_claude(
        &params(2),
        &MergedCursor::default(),
        Some(page(
            vec![
                thread(&older, "openai", 80),
                thread(&shown_first, "openai", 80),
            ],
            Some("page-2"),
        )),
        Some(&claude),
    );
    assert_eq!(ids(&first), vec![&claude_id, &shown_first]);
    let cursor = MergedCursor::parse(first.next_cursor.as_deref()).unwrap();

    // A new session takes the top of the first page and pushes the one already
    // shown onto the next page.
    let second = merge_codex_and_claude(
        &params(2),
        &cursor,
        Some(page(
            vec![thread(&new, "openai", 100), thread(&older, "openai", 80)],
            Some("page-2-moved"),
        )),
        Some(&claude),
    );
    assert_eq!(ids(&second), vec![&new, &older]);
    let cursor = MergedCursor::parse(second.next_cursor.as_deref()).unwrap();
    assert_eq!(cursor.codex.as_deref(), Some("page-2-moved"));
    let third = merge_codex_and_claude(
        &params(2),
        &cursor,
        Some(page(vec![thread(&shown_first, "openai", 80)], None)),
        Some(&claude),
    );
    assert_eq!(
        (ids(&third), third.next_cursor.clone()),
        (vec![shown_first.as_str()], None)
    );

    let mut dashboard = crate::app_shell::sessions::SessionListState::default();
    dashboard.replace_thread_page(first.data, first.next_cursor);
    dashboard.append_thread_page(second.data, second.next_cursor);
    dashboard.append_thread_page(third.data, third.next_cursor);
    assert_eq!(dashboard.row_count(), 4);
}

/// A repeatable stream of numbers for generated listings.
fn numbers(seed: u64) -> impl FnMut() -> u64 {
    let mut state = seed;
    move || {
        state = state
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        state >> 33
    }
}

/// Sessions spread over three seconds, so most of them tie, in an order that
/// has nothing to do with their times or IDs.
fn tied_sessions(prefix: &str, provider: &str, count: usize, seed: u64) -> Vec<Thread> {
    let mut draw = numbers(seed);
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
    /// Codex sessions are archived while the walk is under way.
    removals: bool,
}

impl Walk {
    /// Follows cursors to the end over 400 generated listings. Each walk must
    /// show every session that was there throughout exactly once, and no
    /// archived one twice.
    ///
    /// The Codex store pages by key, as its database does: a cursor names the
    /// last row of a page and stays good when that row is archived. The store
    /// is asked for the size the cursor names, as the backend does. A failed
    /// lookup that leaves nothing to show is an error there, and the caller
    /// asks again.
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
            let antigravity = tied_sessions(
                "agy",
                ANTIGRAVITY_PROVIDER_ID,
                ((seed / 7) % 5) as usize,
                seed + 3_000,
            );
            let mut archived = HashSet::new();
            let mut draw = numbers(seed + 2_000);

            let mut shown = Vec::new();
            let mut cursor = None::<String>;
            let mut ended = false;
            for step in 0..8 * (codex.len() + claude.len() + antigravity.len() + 2) {
                let live: Vec<usize> = (0..codex.len())
                    .filter(|place| !archived.contains(place))
                    .collect();
                if self.removals && step % 2 == 1 && !live.is_empty() {
                    archived.insert(live[draw() as usize % live.len()]);
                }
                let size = if self.resizes {
                    seed as usize + step * 3
                } else {
                    seed as usize
                };
                let mut request = params(1 + (size % 5) as u32);
                request.sort_direction = self
                    .ascending
                    .then_some(codex_app_server_protocol::SortDirection::Asc);
                let down = match (self.outages, (seed as usize + step) % 6) {
                    (true, 1) => Some(Harness::Codex),
                    (true, 3) => Some(Harness::ClaudeCode),
                    // Test losing a known listing, independently of an absent binary.
                    (true, 5) if step > 0 => Some(Harness::Antigravity),
                    _ => None,
                };
                let merged = MergedCursor::parse(cursor.as_deref()).unwrap();
                assert!(
                    merged.codex_shown.len() < merged.codex_request_limit(&request) as usize,
                    "seed {seed}, step {step}: {} rows remembered",
                    merged.codex_shown.len()
                );
                let codex_page = (!merged.codex_done && down != Some(Harness::Codex)).then(|| {
                    let after = merged
                        .codex
                        .as_deref()
                        .map(|place| place.parse::<usize>().unwrap());
                    let mut rest = (0..codex.len()).filter(|place| {
                        after.is_none_or(|after| *place > after) && !archived.contains(place)
                    });
                    let places: Vec<usize> = rest
                        .by_ref()
                        .take(merged.codex_request_limit(&request) as usize)
                        .collect();
                    let next = places
                        .last()
                        .filter(|_| rest.next().is_some())
                        .map(usize::to_string);
                    page(
                        places.iter().map(|place| codex[*place].clone()).collect(),
                        next.as_deref(),
                    )
                });
                let response = merge_page(
                    &request,
                    &merged,
                    codex_page,
                    (down != Some(Harness::ClaudeCode)).then_some(&claude[..]),
                    (down != Some(Harness::Antigravity)).then_some(&antigravity[..]),
                );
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

            let archived: HashSet<&str> = archived
                .iter()
                .map(|place| codex[*place].id.as_str())
                .collect();
            let mut expected: Vec<&str> = codex
                .iter()
                .chain(&claude)
                .chain(&antigravity)
                .map(|session| session.id.as_str())
                .filter(|id| !archived.contains(id))
                .collect();
            expected.sort();
            shown.sort();
            let kept: Vec<&str> = shown
                .iter()
                .map(String::as_str)
                .filter(|id| !archived.contains(id))
                .collect();
            assert_eq!(kept, expected, "seed {seed}");
            let mut once = shown.clone();
            once.dedup();
            assert_eq!(shown, once, "seed {seed}: an archived session came twice");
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
            ..Walk::default()
        }
        .shows_every_session_once();
    }
}

#[test]
fn sessions_archived_during_a_walk_hide_no_other_session() {
    for ascending in [false, true] {
        Walk {
            ascending,
            removals: true,
            ..Walk::default()
        }
        .shows_every_session_once();
        Walk {
            ascending,
            resizes: true,
            outages: true,
            removals: true,
            ..Walk::default()
        }
        .shows_every_session_once();
        Walk {
            ascending,
            resizes: true,
            outages: true,
            unordered: true,
            removals: true,
        }
        .shows_every_session_once();
    }
}
