//! Threads and listings for the tests of the combined session list.

use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadListParams;
use codex_app_server_protocol::ThreadListResponse;

pub(super) fn thread(id: &str, provider: &str, recency: i64) -> Thread {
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

pub(super) fn params(limit: u32) -> ThreadListParams {
    serde_json::from_value(serde_json::json!({"limit": limit})).expect("list params")
}

pub(super) fn page(threads: Vec<Thread>, next: Option<&str>) -> ThreadListResponse {
    ThreadListResponse {
        data: threads,
        read_states: None,
        next_cursor: next.map(str::to_string),
        backwards_cursor: None,
    }
}

pub(super) fn ids(response: &ThreadListResponse) -> Vec<&str> {
    response
        .data
        .iter()
        .map(|thread| thread.id.as_str())
        .collect()
}
