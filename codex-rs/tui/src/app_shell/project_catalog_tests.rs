use super::*;
use pretty_assertions::assert_eq;

fn chat(id: &str, recency: i64) -> Thread {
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

fn ids(threads: &[Thread]) -> Vec<&str> {
    threads.iter().map(|thread| thread.id.as_str()).collect()
}

#[test]
fn a_longer_fetch_for_the_next_page_keeps_the_pages_before_it() {
    // Twelve chats within one second, in Codex's millisecond order. Each page
    // fetches its own rows, the pages before it, and one more.
    let codex: Vec<Thread> = ["e", "b", "g", "a", "f", "c", "h", "d", "j", "i", "k", "l"]
        .into_iter()
        .map(|id| chat(id, 100))
        .collect();
    let fetched = |pages: usize| codex[..pages * PAGE_SIZE as usize + 1].to_vec();

    let mut first = vec![None];
    let (page_one, next) = page_of(fetched(1), &mut first);
    let mut second = vec![None, next.clone()];
    let (page_two, _) = page_of(fetched(2), &mut second);

    assert_eq!(
        (ids(&page_one), next, ids(&page_two)),
        (
            vec!["e", "b", "g", "a", "f"],
            Some("5".to_string()),
            vec!["c", "h", "d", "j", "i"],
        )
    );
}

#[test]
fn chats_from_both_harnesses_are_newest_first_and_a_vanished_page_falls_back() {
    let claude = [chat("claude-new", 300), chat("claude-old", 100)];
    let codex = [
        chat("codex-a", 250),
        chat("codex-b", 200),
        chat("codex-c", 150),
        chat("codex-d", 50),
    ];
    let threads: Vec<Thread> = claude.into_iter().chain(codex).collect();

    // The third page is gone, so the last page that still exists is shown.
    let mut stack = vec![None, Some("5".to_string()), Some("10".to_string())];
    let (last_page, next) = page_of(threads.clone(), &mut stack);
    let mut first = vec![None];
    let (first_page, first_next) = page_of(threads, &mut first);

    assert_eq!(
        (ids(&first_page), first_next, ids(&last_page), next, stack),
        (
            vec!["claude-new", "codex-a", "codex-b", "codex-c", "claude-old"],
            Some("5".to_string()),
            vec!["codex-d"],
            None,
            vec![None, Some("5".to_string())],
        )
    );
}

#[tokio::test]
async fn expanding_a_cached_collapsed_group_loads_its_page() {
    let home = tempfile::tempdir().unwrap();
    let db = azel_projects::Catalog::open(home.path()).await.unwrap();
    let project = db.create("Research", None).await.unwrap();
    let lib = Library {
        db,
        codex: None,
        claude: "claude".into(),
        antigravity: "antigravity".into(),
        codex_host: None,
        legacy_file: home.path().join("legacy.json"),
    };
    let params = serde_json::from_value::<ThreadListParams>(serde_json::json!({})).unwrap();
    let collapsed = load(
        lib.clone(),
        None,
        params.clone(),
        HashMap::new(),
        BridgedChats::default(),
        HashSet::new(),
        Vec::new(),
    )
    .await
    .unwrap();
    assert!(!collapsed[0].expanded);
    let expanded = load(
        lib,
        None,
        params,
        HashMap::new(),
        BridgedChats::default(),
        [project.0].into(),
        collapsed,
    )
    .await
    .unwrap();
    assert!(expanded[0].expanded);
}
