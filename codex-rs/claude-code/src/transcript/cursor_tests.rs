use super::*;
use pretty_assertions::assert_eq;
use serde_json::json;
use std::io::Write;

fn append(path: &Path, text: &str) {
    let mut file = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
        .expect("open transcript");
    file.write_all(text.as_bytes()).expect("append");
}

fn line(record: &Value) -> String {
    format!("{record}\n")
}

#[test]
fn fields_before_or_after_the_record_type_are_projected_the_same_way() {
    for (kind, expected) in [
        (
            "assistant",
            json!({"type":"assistant","message":{"text":"hello"},"uuid":"u"}),
        ),
        ("progress", json!({"type":"progress","uuid":"u"})),
    ] {
        for line in [
            format!(r#"{{"type":"{kind}","message":{{"text":"hello"}},"uuid":"u"}}"#),
            format!(r#"{{"message":{{"text":"hello"}},"uuid":"u","type":"{kind}"}}"#),
        ] {
            assert_eq!(conversation_record(&line).flatten(), Some(expected.clone()));
        }
    }
}

#[test]
fn a_cursor_reads_only_what_was_appended() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("session.jsonl");
    let prompt = json!({"type": "user", "uuid": "u1", "parentUuid": null,
                        "message": {"content": "hello"}});
    let reply = json!({"type": "assistant", "uuid": "a1", "parentUuid": "u1",
                       "message": {"content": [{"type": "text", "text": "hi"}]}});
    append(&path, &line(&prompt));
    append(&path, "not json\n[1]\n");
    let mut cursor = TranscriptCursor::default();

    let first = cursor.read(&path).expect("first read");
    let unchanged = cursor.read(&path).expect("unchanged read");
    // A record Claude Code is still writing is left for the next read.
    let unfinished = line(&reply);
    let (written, rest) = unfinished.split_at(20);
    append(&path, written);
    let partial = cursor.read(&path).expect("partial read");
    append(&path, rest);
    let appended = cursor.read(&path).expect("appended read");

    let read = |growth, records| TranscriptRead { growth, records };
    assert_eq!(
        (first, unchanged, partial, appended),
        (
            read(Growth::Whole, vec![prompt]),
            read(Growth::Unchanged, Vec::new()),
            read(Growth::Appended, Vec::new()),
            read(Growth::Appended, vec![reply]),
        )
    );
}

#[test]
fn records_without_conversation_content_keep_only_their_links() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("session.jsonl");
    let records = [
        json!({"type": "attachment", "uuid": "t1", "parentUuid": "u1", "isSidechain": false,
               "timestamp": "2026-12-03T10:00:00Z", "sessionId": "s",
               "attachment": {"type": "file", "content": "a large file"}}),
        json!({"type": "system", "subtype": "compact_boundary", "uuid": "c1", "parentUuid": null,
               "logicalParentUuid": "t1", "compactMetadata": {"preTokens": 9}}),
        json!({"type": "last-prompt", "leafUuid": null, "explicit": true, "lastPrompt": "hello"}),
        json!({"type": "api-request-blob", "blob": {"messages": ["a large request"]}}),
        json!({"type": "attachment", "uuid": "t2", "attachment": "unexpected"}),
    ];
    append(&path, &records.iter().map(line).collect::<String>());

    assert_eq!(
        TranscriptCursor::default().read(&path).expect("read"),
        TranscriptRead {
            growth: Growth::Whole,
            records: vec![
                json!({"type": "attachment", "uuid": "t1", "parentUuid": "u1", "isSidechain": false,
                       "timestamp": "2026-12-03T10:00:00Z", "attachment": {"type": "file"}}),
                json!({"type": "system", "subtype": "compact_boundary", "uuid": "c1",
                       "parentUuid": null, "logicalParentUuid": "t1"}),
                json!({"type": "last-prompt", "leafUuid": null, "explicit": true}),
                json!({"type": "api-request-blob"}),
                json!({"type": "attachment", "uuid": "t2", "attachment": {}}),
            ],
        }
    );
}

#[test]
fn a_rewritten_or_replaced_transcript_is_read_again_from_its_start() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("session.jsonl");
    let record = |uuid: &str| json!({"type": "user", "uuid": uuid, "message": {"content": uuid}});
    let uuids = |read: TranscriptRead| -> (Growth, Vec<String>) {
        let uuids = read.records.iter().map(|record| record["uuid"].to_string());
        (read.growth, uuids.collect())
    };
    append(&path, &line(&record("u1")));
    append(&path, &line(&record("u2")));
    let mut cursor = TranscriptCursor::default();
    cursor.read(&path).expect("first read");

    // Claude Code cut the last record out in place, then wrote two more.
    let kept = line(&record("u1"));
    fs::write(
        &path,
        format!("{kept}{}{}", line(&record("u3")), line(&record("u4"))),
    )
    .expect("rewrite in place");
    let rewritten = uuids(cursor.read(&path).expect("rewritten read"));

    // A different file under the same name.
    let replacement = dir.path().join("replacement.jsonl");
    let longer: String = ["u5", "u6", "u7", "u8"]
        .map(|uuid| line(&record(uuid)))
        .concat();
    fs::write(&replacement, longer).expect("write replacement");
    fs::rename(&replacement, &path).expect("replace");
    let replaced = uuids(cursor.read(&path).expect("replaced read"));

    fs::write(&path, line(&record("u9"))).expect("truncate");
    let shorter = uuids(cursor.read(&path).expect("shorter read"));

    let whole = |uuids: &[&str]| {
        let uuids = uuids.iter().map(|uuid| format!("\"{uuid}\""));
        (Growth::Whole, uuids.collect::<Vec<_>>())
    };
    assert_eq!(
        (rewritten, replaced, shorter),
        (
            whole(&["u1", "u3", "u4"]),
            whole(&["u5", "u6", "u7", "u8"]),
            whole(&["u9"]),
        )
    );
}

#[test]
fn a_transcript_that_cannot_be_read_leaves_the_cursor_where_it_was() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("session.jsonl");
    let record = json!({"type": "user", "uuid": "u1", "message": {"content": "hello"}});
    append(&path, &line(&record));
    let mut cursor = TranscriptCursor::default();
    cursor.read(&path).expect("first read");
    let moved = dir.path().join("moved.jsonl");
    fs::rename(&path, &moved).expect("move away");

    let missing = cursor.read(&path).map_err(|error| error.kind());
    fs::rename(&moved, &path).expect("move back");

    assert_eq!(
        (missing, cursor.read(&path).expect("read").growth),
        (Err(io::ErrorKind::NotFound), Growth::Unchanged)
    );
}
