use super::*;
use pretty_assertions::assert_eq;

const FIRST: &str = "0f0e0d0c-0b0a-4908-8706-050403020100";
const SECOND: &str = "1f1e1d1c-1b1a-4918-8716-151413121110";
const THIRD_V7: &str = "019dabc1-0ef5-7431-b81c-03037f51f62c";

fn thread(id: &str, created_at: i64, updated_at: i64) -> Thread {
    serde_json::from_value(serde_json::json!({
        "id": id,
        "sessionId": id,
        "forkedFromId": null,
        "parentThreadId": null,
        "preview": format!("prompt {created_at}"),
        "ephemeral": false,
        "projectId": null,
        "modelProvider": "claude-code",
        "model": null,
        "reasoningEffort": null,
        "createdAt": created_at,
        "updatedAt": updated_at,
        "recencyAt": null,
        "status": {"type": "notLoaded"},
        "path": format!("/claude/projects/-work/{id}.jsonl"),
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

fn row_ids(page: &PickerPage) -> Vec<String> {
    page.rows
        .iter()
        .filter_map(|row| row.thread_id)
        .map(|thread_id| thread_id.to_string())
        .collect()
}

#[test]
fn page_lists_every_session_newest_first_by_the_sort_key() {
    let threads = vec![
        thread(FIRST, 1, 30),
        thread(SECOND, 2, 10),
        thread(THIRD_V7, 3, 20),
    ];

    let by_update = claude_page(threads.clone(), ThreadSortKey::UpdatedAt);
    assert_eq!(row_ids(&by_update), vec![FIRST, THIRD_V7, SECOND]);
    assert_eq!(by_update.num_scanned_files, 3);
    assert!(by_update.next_cursor.is_none());
    assert!(!by_update.reached_scan_cap);

    let by_creation = claude_page(threads.clone(), ThreadSortKey::CreatedAt);
    assert_eq!(row_ids(&by_creation), vec![THIRD_V7, SECOND, FIRST]);

    // Without a recency value the session falls back to its creation time.
    let by_recency = claude_page(threads, ThreadSortKey::RecencyAt);
    assert_eq!(row_ids(&by_recency), vec![THIRD_V7, SECOND, FIRST]);
}

#[test]
fn rows_carry_no_rollout_path() {
    let page = claude_page(vec![thread(FIRST, 1, 1)], ThreadSortKey::UpdatedAt);

    let paths: Vec<_> = page.rows.iter().map(|row| row.path.clone()).collect();
    assert_eq!(paths, vec![None]);
    assert_eq!(page.rows[0].preview, "prompt 1");
    assert_eq!(page.rows[0].cwd, Some(std::path::PathBuf::from("/work")));
}

#[test]
fn an_empty_store_is_one_empty_page() {
    let page = claude_page(Vec::new(), ThreadSortKey::UpdatedAt);

    assert!(page.rows.is_empty());
    assert!(page.next_cursor.is_none());
}
