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
        "<bash-input>ls</bash-input>",
        "<bash-stdout>a.rs</bash-stdout><bash-stderr></bash-stderr>",
        "<bash-stderr>no such file</bash-stderr>",
        "<user-memory-input>prefer tabs</user-memory-input>",
        "<user-prompt-submit-hook>checked</user-prompt-submit-hook>",
        "<new-diagnostics>a.rs: unused import</new-diagnostics>",
        "<fork-boilerplate>continue from the copy</fork-boilerplate>",
        "<cross-session-message from=\"other\">done</cross-session-message>",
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
        ([true; 15], [false; 8])
    );
}

fn typed_prompt(record: serde_json::Value) -> Option<String> {
    let line = record.to_string();
    serde_json::from_str::<Record<'_>>(&line)
        .expect("record")
        .typed_prompt()
}

#[test]
fn a_typed_prompt_is_found_after_generated_blocks() {
    let prompts = [
        json!({"type": "user", "message": {"content": [
            {"type": "text", "text": "<ide_opened_file>The user opened a.rs</ide_opened_file>"},
            {"type": "text", "text": "<ide_selection>fn main() {}</ide_selection>"},
            {"type": "text", "text": "\n fix the bug\nand add a test"}]}}),
        json!({"type": "user", "message": {"content": [
            {"type": "image", "source": {"type": "base64", "data": "AAAA"}},
            {"type": "text", "text": "  "},
            {"type": "text", "text": "describe this"}]}}),
        json!({"type": "user", "message": {"content": [
            {"type": "text", "text": "<system-reminder>context</system-reminder>"},
            {"type": "tool_result", "tool_use_id": "toolu_1", "content": "ok"}]}}),
        json!({"type": "user", "message": {"content": "<bash-input>ls</bash-input>"}}),
        json!({"type": "user", "message": {"content": [
            {"type": "text", "text": "[Request interrupted by user]"}]}}),
        json!({"type": "user", "message": {"content": "<html> explain this page"}}),
    ];

    assert_eq!(
        prompts.map(typed_prompt),
        [
            Some("fix the bug".to_string()),
            Some("describe this".to_string()),
            None,
            None,
            None,
            Some("<html> explain this page".to_string()),
        ]
    );
}

#[test]
fn interrupt_markers_are_recognized() {
    assert_eq!(
        [
            "[Request interrupted by user]",
            "[Request interrupted by user for tool use]",
            "[Requesting a review]",
            "[Request interrupted by user] Why do I see this message?",
        ]
        .map(is_interrupt_marker),
        [true, true, false, false]
    );
}

#[test]
fn unknown_messages_keep_metadata_and_unknown_blocks_keep_later_prompts() {
    let line = r#"{"cwd":"/work","aiTitle":"Demo","message":true}"#;
    let record: Record<'_> = serde_json::from_str(line).unwrap();
    assert_eq!(record.cwd.as_deref(), Some("/work"));
    assert_eq!(record.ai_title.as_deref(), Some("Demo"));
    assert_eq!(record.typed_prompt(), None);
    assert_eq!(
        typed_prompt(json!({"type":"user","message":{"content":[3,
            {"type":"text","text":"[Request interrupted by user]"},
            {"type":"text","text":"Please continue"}]}})),
        Some("Please continue".to_owned())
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
