use super::*;
use pretty_assertions::assert_eq;
use std::io::Cursor;

fn transcript(rows: &[Value]) -> Vec<u8> {
    let mut bytes = Vec::new();
    for row in rows {
        serde_json::to_writer(&mut bytes, row).unwrap();
        bytes.push(b'\n');
    }
    bytes
}

const TIME: &str = "2026-12-10T16:00:00Z";

#[test]
fn compressed_and_plain_rollouts_share_response_ids_and_legacy_updates_count_once() {
    let root = tempfile::tempdir().unwrap();
    let counter = |total, last| {
        json!({"type":"event_msg","timestamp":TIME,"payload":{"type":"token_count","info":{
            "last_token_usage":{"total_tokens":last},"total_token_usage":{"total_tokens":total}
        }}})
    };
    let first = json!({"type":"turn_context","payload":{"model":"first"}});
    let second = json!({"type":"turn_context","payload":{"model":"second"}});
    let response = json!({"type":"token_usage_record","timestamp":TIME,"payload":{
        "response_id":"abc","usage":{"total_tokens":25},"thread_token_usage":{"total_tokens":35}
    }});
    let history = transcript(&[
        first,
        counter(10, 10),
        counter(10, 10),
        second.clone(),
        counter(35, 25),
        response.clone(),
        counter(35, 25),
    ]);
    let compressed = zstd::stream::encode_all(Cursor::new(history), 1).unwrap();
    fs::write(root.path().join("rollout-old.jsonl.zst"), compressed).unwrap();
    let file = root.path().join("rollout-fork.jsonl");
    fs::write(&file, transcript(&[second.clone(), response])).unwrap();

    let read = || {
        scan(
            Source::Codex,
            vec![root.path().to_owned()],
            &root.path().join("cache"),
        )
        .unwrap()
    };
    let result = read();
    let rows = result["rows"].as_array().unwrap();
    assert_eq!(rows.len(), 2);
    assert_eq!(
        (&rows[0]["model"], &rows[0]["tokens"]),
        (&json!("first"), &json!(10))
    );
    assert_eq!(
        (&rows[1]["model"], &rows[1]["tokens"]),
        (&json!("second"), &json!(25))
    );
    assert_eq!(read(), result);
    fs::write(&file, transcript(&[second, counter(7, 7)])).unwrap();
    assert_eq!(read()["rows"][1]["tokens"], 32);
    fs::remove_file(file).unwrap();
    assert_eq!(read(), result);
}

#[test]
fn claude_content_blocks_share_a_message_and_cache_tokens_are_distinct() {
    let root = tempfile::tempdir().unwrap();
    let assistant = |output| {
        json!({"type":"assistant","timestamp":TIME,"message":{
            "id":"msg_1", "model":"sonnet", "usage":{"input_tokens":10,"cache_read_input_tokens":15,
            "cache_creation_input_tokens":5,"output_tokens":output}
        }})
    };
    let file = root
        .path()
        .join("00000000-0000-0000-0000-000000000001.jsonl");
    fs::write(file, transcript(&[assistant(0), assistant(5)])).unwrap();
    let result = scan(
        Source::Claude,
        vec![root.path().to_owned()],
        &root.path().join("cache"),
    )
    .unwrap();
    assert_eq!(result["rows"][0]["tokens"], 35);
}

#[test]
fn antigravity_reads_only_the_full_transcript_and_counts_each_planner_step() {
    let root = tempfile::tempdir().unwrap();
    let logs = root.path().join("chat/.system_generated/logs");
    fs::create_dir_all(&logs).unwrap();
    let planner = |step| {
        json!({"source":"MODEL","step_index":step,"created_at":TIME,"model":"gemini",
        "input_tokens":7,"cache_read_tokens":15,"output_tokens":5})
    };
    let bytes = transcript(&[planner(1), planner(2), planner(2)]);
    for name in ["transcript.jsonl", "transcript_full.jsonl"] {
        fs::write(logs.join(name), &bytes).unwrap();
    }
    let result = scan(
        Source::Antigravity,
        vec![root.path().to_owned()],
        &root.path().join("cache"),
    )
    .unwrap();
    assert_eq!(result["rows"][0]["tokens"], 54);
}
