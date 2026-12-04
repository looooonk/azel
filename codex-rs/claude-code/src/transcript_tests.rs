use super::*;
use pretty_assertions::assert_eq;
use serde_json::json;

#[test]
fn only_claude_code_wrappers_count_as_generated_text() {
    let generated = [
        "<command-name>/compact</command-name>",
        "<local-command-stdout>done</local-command-stdout>",
        "  <system-reminder>\nKeep going.\n</system-reminder>",
        "<task-notification>\n<task-id>t1</task-id>\n</task-notification>",
        "<ide_opened_file>The user opened a.rs</ide_opened_file>",
        "<tick>",
        "<channel source=\"chat\">hello</channel>",
    ];
    let typed = [
        "<html> Please explain this page",
        "<div class=\"card\">why is this not centered?</div>",
        "<Foo-Bar>component</Foo-Bar>",
        "<my-element> never closes",
        "<my-element>closed user component</my-element>",
        "<= 5 should also match",
        "<3",
        "plain text with a <system-reminder>quoted</system-reminder> later",
    ];

    assert_eq!(
        (
            generated.map(is_generated_prompt),
            typed.map(is_generated_prompt)
        ),
        ([true; 7], [false; 8])
    );
}

#[test]
fn interrupt_markers_are_recognized() {
    assert_eq!(
        [
            "[Request interrupted by user]",
            "[Request interrupted by user for tool use]",
            "[Requesting a review]",
        ]
        .map(is_interrupt_marker),
        [true, true, false]
    );
}

#[test]
fn a_transcript_survives_invalid_bytes_and_an_unfinished_line() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("session.jsonl");
    let mut bytes = b"{\"uuid\":\"a\"}\nnot json\n[1]\n{\"uuid\":\"b\",\"text\":\"caf".to_vec();
    bytes.extend([0xff, b'"', b'}', b'\n']);
    bytes.extend(b"{\"uuid\":\"c\",\"te");
    fs::write(&path, &bytes).expect("write transcript");

    let mut records = Vec::new();
    let offset = read_transcript_from(&path, 0, |record| records.push(record)).expect("read");
    assert_eq!(
        (records, offset),
        (
            vec![
                json!({"uuid": "a"}),
                json!({"uuid": "b", "text": "caf\u{fffd}"})
            ],
            u64::try_from(bytes.len() - b"{\"uuid\":\"c\",\"te".len()).expect("offset"),
        )
    );

    // The unfinished line is read once Claude Code completes it.
    bytes.extend(b"xt\":\"done\"}\n");
    fs::write(&path, &bytes).expect("append");
    let mut appended = Vec::new();
    let end = read_transcript_from(&path, offset, |record| appended.push(record)).expect("read");
    assert_eq!(
        (appended, end),
        (
            vec![json!({"uuid": "c", "text": "done"})],
            u64::try_from(bytes.len()).expect("offset")
        )
    );
}

#[test]
fn a_final_record_without_a_newline_is_read() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("session.jsonl");
    fs::write(&path, "{\"uuid\":\"a\"}\n{\"uuid\":\"b\"}").expect("write transcript");

    assert_eq!(
        read_transcript(&path).expect("read"),
        vec![json!({"uuid": "a"}), json!({"uuid": "b"})]
    );
}
