use super::*;
use pretty_assertions::assert_eq;
use std::fs;
use std::io::Cursor;

const START: i64 = 1_797_000_000;
const WEEK: i64 = 10_080;

/// A saved token count, `offset` seconds after `START`.
fn count(offset: i64, limit: Value, primary: Value, secondary: Value) -> Value {
    let time = DateTime::from_timestamp(START + offset, 0).unwrap();
    json!({"type": "event_msg", "timestamp": time.to_rfc3339(), "payload": {
        "type": "token_count", "info": null,
        "rate_limits": {"limit_id": limit, "primary": primary, "secondary": secondary}
    }})
}

fn window(minutes: i64, used: f64, resets_at: i64) -> Value {
    json!({"used_percent": used, "window_minutes": minutes, "resets_at": START + resets_at})
}

fn transcript(rows: &[Value]) -> String {
    rows.iter().map(|row| format!("{row}\n")).collect()
}

fn reading(offset: i64, used: f64, resets_at: i64) -> Value {
    json!({"time": START + offset, "usedPercent": used, "resetsAt": START + resets_at})
}

#[test]
fn sessions_combine_into_the_changes_of_each_window() {
    let root = tempfile::tempdir().unwrap();
    let plain = transcript(&[
        json!({"type": "event_msg", "timestamp": "2026-12-10T16:00:00Z", "payload": {"type": "token_count"}}),
        count(0, json!("codex"), window(WEEK, 10.0, 9_000), Value::Null),
        count(60, json!("codex"), window(WEEK, 10.0, 9_002), Value::Null),
        count(120, json!("codex"), window(WEEK, 12.5, 9_000), Value::Null),
        // A single model's limit isn't the subscription's.
        count(
            130,
            json!("codex_other"),
            window(WEEK, 90.0, 9_000),
            Value::Null,
        ),
    ]);
    // A second session still reports the older limits, then sees the window reset early.
    let compressed = transcript(&[
        count(
            90,
            Value::Null,
            window(300, 40.0, 4_000),
            window(WEEK, 10.0, 9_000),
        ),
        count(
            150,
            Value::Null,
            window(300, 40.0, 4_000),
            window(WEEK, 10.0, 9_000),
        ),
        count(
            200,
            Value::Null,
            window(300, 41.0, 4_000),
            window(WEEK, 0.0, 99_000),
        ),
    ]);
    fs::write(root.path().join("rollout-a.jsonl"), plain).unwrap();
    fs::write(
        root.path().join("rollout-b.jsonl.zst"),
        zstd::stream::encode_all(Cursor::new(compressed), 1).unwrap(),
    )
    .unwrap();
    fs::write(
        root.path().join("rollout-broken.jsonl.zst"),
        "not compressed",
    )
    .unwrap();
    let roots = vec![root.path().to_owned(), root.path().join("missing")];

    assert_eq!(
        scan(roots.clone(), 0).unwrap(),
        json!({"windows": [
            {"windowDurationMins": 300, "readings": [
                reading(90, 40.0, 4_000), reading(150, 40.0, 4_000), reading(200, 41.0, 4_000)
            ]},
            {"windowDurationMins": WEEK, "readings": [
                reading(0, 10.0, 9_000), reading(90, 10.0, 9_000),
                reading(120, 12.5, 9_000), reading(150, 12.5, 9_000), reading(200, 0.0, 99_000)
            ]}
        ]})
    );
    assert_eq!(
        scan(roots, START + 200).unwrap()["windows"][1]["readings"],
        json!([reading(200, 0.0, 99_000)])
    );
}

#[test]
fn unchanged_sessions_are_not_read_again() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("rollout-a.jsonl");
    let row = count(0, json!("codex"), window(WEEK, 10.0, 9_000), Value::Null);
    fs::write(&path, transcript(&[row])).unwrap();
    let roots = vec![root.path().to_owned()];
    // The file says it was last written before the reading in it, so only its date can leave it out.
    let file = File::options().write(true).open(&path).unwrap();
    file.set_modified(UNIX_EPOCH + Duration::from_secs(1_000))
        .unwrap();
    assert_eq!(scan(roots.clone(), 2_000).unwrap(), json!({"windows": []}));
    assert_eq!(
        scan(roots, 1_000).unwrap()["windows"][0]["readings"],
        json!([reading(0, 10.0, 9_000)])
    );
}
