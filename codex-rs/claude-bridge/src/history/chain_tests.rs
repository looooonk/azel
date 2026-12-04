use super::*;
use pretty_assertions::assert_eq;
use serde_json::json;

/// The UUIDs of the rows kept from `records`, in file order.
fn kept(side: Side, records: &[Value]) -> Vec<String> {
    let mut links = Links::new(side);
    let rows: Vec<_> = records.iter().map(|record| links.push(record)).collect();
    let kept = links.kept();
    records
        .iter()
        .zip(rows)
        .filter(|(_, row)| row.is_some_and(|row| kept[row]))
        .filter_map(|(record, _)| record["uuid"].as_str())
        .map(str::to_string)
        .collect()
}

fn row(kind: &str, uuid: &str, parent: Option<&str>) -> Value {
    json!({"type": kind, "uuid": uuid, "parentUuid": parent})
}

#[test]
fn the_path_runs_from_the_last_record_to_the_first() {
    let records = [
        row("user", "u1", None),
        row("assistant", "a1", Some("u1")),
        row("assistant", "a2", Some("u1")),
        row("attachment", "t1", Some("a2")),
        // Neither a file snapshot nor a fork briefing ends a conversation.
        json!({"type": "system", "subtype": "file_snapshot", "uuid": "s1", "parentUuid": "a1"}),
        json!({"type": "attachment", "attachment": {"type": "fork_briefing"},
               "uuid": "f1", "parentUuid": "a1"}),
    ];

    assert_eq!(kept(Side::Session, &records), ["u1", "a2", "t1"]);
}

#[test]
fn a_sessions_sidechain_records_do_not_end_its_conversation() {
    let records = [
        row("user", "u1", None),
        row("assistant", "a1", Some("u1")),
        row("assistant", "a2", Some("u1")),
        json!({"type": "assistant", "uuid": "side", "parentUuid": "a1", "isSidechain": true}),
    ];

    assert_eq!(
        (
            kept(Side::Session, &records),
            kept(Side::Subagent, &records)
        ),
        (
            vec!["u1".to_string(), "a2".to_string()],
            vec!["u1".to_string(), "a1".to_string(), "side".to_string()],
        )
    );
}

#[test]
fn links_that_loop_or_lead_nowhere_do_not_hide_records() {
    let records = [
        row("user", "u1", Some("a2")),
        row("assistant", "a1", Some("u1")),
        row("assistant", "a2", Some("a1")),
        row("user", "u2", Some("missing")),
        row("user", "u3", Some("u3")),
        // Skipped records that name each other lead nowhere either.
        row("progress", "p1", Some("p2")),
        row("progress", "p2", Some("p1")),
        row("assistant", "a3", Some("p1")),
    ];

    assert_eq!(
        kept(Side::Session, &records),
        ["u1", "a1", "a2", "u2", "u3", "a3"]
    );
}

#[test]
fn a_repeated_checkpoint_keeps_the_rewind_and_a_plain_one_ends_it() {
    let checkpoint = |leaf: &str, explicit: bool| {
        let mut record = json!({"type": "last-prompt", "leafUuid": leaf});
        if explicit {
            record["explicit"] = json!(true);
        }
        record
    };
    let conversation = [
        row("user", "u1", None),
        row("assistant", "a1", Some("u1")),
        row("user", "u2", Some("a1")),
        row("assistant", "a2", Some("u2")),
    ];
    let with = |tail: &[Value]| {
        let records: Vec<Value> = conversation.iter().chain(tail).cloned().collect();
        kept(Side::Session, &records)
    };

    assert_eq!(
        (
            with(&[checkpoint("a1", true), checkpoint("a1", false)]),
            with(&[checkpoint("a1", true), checkpoint("a2", false)]),
            // A checkpoint Claude Code withdrew names no record.
            with(&[
                checkpoint("a1", true),
                checkpoint("00000000-0000-0000-0000-000000000000", true)
            ]),
            // Compacting the conversation ends a rewind too.
            with(&[
                checkpoint("a1", true),
                json!({"type": "system", "subtype": "compact_boundary", "uuid": "c1",
                       "parentUuid": null, "logicalParentUuid": "a2"}),
            ]),
        ),
        (
            vec!["u1".to_string(), "a1".to_string()],
            vec![
                "u1".to_string(),
                "a1".to_string(),
                "u2".to_string(),
                "a2".to_string()
            ],
            vec![
                "u1".to_string(),
                "a1".to_string(),
                "u2".to_string(),
                "a2".to_string()
            ],
            vec![
                "u1".to_string(),
                "a1".to_string(),
                "u2".to_string(),
                "a2".to_string(),
                "c1".to_string()
            ],
        )
    );
}

#[test]
fn rewinding_into_an_emptied_conversation_brings_it_back() {
    let records = [
        row("user", "u1", None),
        row("assistant", "a1", Some("u1")),
        json!({"type": "last-prompt", "leafUuid": null, "explicit": true}),
        row("user", "u2", None),
        json!({"type": "last-prompt", "leafUuid": "a1", "explicit": true}),
    ];

    assert_eq!(
        (
            kept(Side::Session, &records[..4]),
            kept(Side::Session, &records)
        ),
        (
            vec!["u2".to_string()],
            vec!["u1".to_string(), "a1".to_string(), "u2".to_string()],
        )
    );
}
