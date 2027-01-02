//! Contract tests against sessions recorded from supported Claude Code releases.
//!
//! The recordings cover a two-turn permission exchange on 2.1.332 and the
//! initialization, assistant reply and result of headless turns on later releases.

use super::*;
use pretty_assertions::assert_eq;
use serde::Deserialize;
use serde_json::Value;
use serde_json::json;
use std::collections::BTreeMap;

const OUTPUT: &str = include_str!("../../tests/fixtures/2.1.332/permission_turn.output.jsonl");
const INPUT: &str = include_str!("../../tests/fixtures/2.1.332/permission_turn.input.jsonl");
const PERMISSION_REQUEST_ID: &str = "ed30911b-5c6f-4530-bcd7-19898b5c0c25";

fn recorded_output() -> Vec<OutputMessage> {
    OUTPUT
        .lines()
        .map(|line| OutputMessage::parse_line(line).expect("recorded line is a JSON object"))
        .collect()
}

fn check_completed_turn(version: &str, output: &str) {
    let messages: Vec<_> = output
        .lines()
        .map(|line| OutputMessage::parse_line(line).expect("recorded output"))
        .collect();
    let [
        OutputMessage::System(SystemMessage::Init(init)),
        OutputMessage::Assistant(reply),
        OutputMessage::Result(result),
    ] = messages.as_slice()
    else {
        panic!("expected the session initialization, reply and result");
    };
    assert_eq!(init.claude_code_version.as_deref(), Some(version));
    assert_eq!(init.session_id, result.session_id);
    assert_eq!(init.model, reply.message.model);
    assert_eq!(result.result.as_deref(), Some("AZEL_READY"));
    assert_eq!(result.stop_reason.as_deref(), Some("end_turn"));
    assert!(!result.is_error);
}

#[test]
fn decodes_the_completed_turn_from_claude_code_2_1_334() {
    check_completed_turn(
        "2.1.334",
        include_str!("../../tests/fixtures/2.1.334/successful_turn.output.jsonl"),
    );
}

#[test]
fn decodes_the_completed_turn_from_the_latest_tested_release() {
    check_completed_turn(
        &crate::supported_versions().tested.to_string(),
        include_str!("../../tests/fixtures/2.1.358/successful_turn.output.jsonl"),
    );
}

fn label(message: &OutputMessage) -> String {
    match message {
        OutputMessage::System(SystemMessage::Init(_)) => "system:init".to_string(),
        OutputMessage::System(SystemMessage::Status { .. }) => "system:status".to_string(),
        OutputMessage::System(SystemMessage::PermissionDenied(_)) => {
            "system:permission_denied".to_string()
        }
        OutputMessage::System(SystemMessage::Other { subtype, .. }) => {
            format!("system:other:{subtype}")
        }
        OutputMessage::Assistant(_) => "assistant".to_string(),
        OutputMessage::User(_) => "user".to_string(),
        OutputMessage::StreamEvent(event) => match &event.event {
            StreamEventPayload::MessageStart { .. } => "stream:message_start",
            StreamEventPayload::ContentBlockStart { .. } => "stream:content_block_start",
            StreamEventPayload::ContentBlockDelta { .. } => "stream:content_block_delta",
            StreamEventPayload::ContentBlockStop { .. } => "stream:content_block_stop",
            StreamEventPayload::MessageDelta { .. } => "stream:message_delta",
            StreamEventPayload::MessageStop => "stream:message_stop",
            StreamEventPayload::Other => "stream:other",
        }
        .to_string(),
        OutputMessage::Result(result) => format!("result:{}", result.subtype),
        OutputMessage::RateLimit(_) => "rate_limit".to_string(),
        OutputMessage::ToolProgress(_) => "tool_progress".to_string(),
        OutputMessage::ControlRequest(request) => match &request.request {
            HostRequest::CanUseTool(_) => "control_request:can_use_tool".to_string(),
            HostRequest::Other { subtype, .. } => format!("control_request:other:{subtype}"),
        },
        OutputMessage::ControlResponse(ControlResponse::Success { .. }) => {
            "control_response:success".to_string()
        }
        OutputMessage::ControlResponse(ControlResponse::Error { .. }) => {
            "control_response:error".to_string()
        }
        OutputMessage::ControlCancelRequest { .. } => "control_cancel_request".to_string(),
        OutputMessage::Unrecognized(unrecognized) => {
            format!(
                "unrecognized:{}:{:?}",
                unrecognized.kind, unrecognized.reason
            )
        }
    }
}

#[test]
fn every_recorded_message_decodes_to_a_known_shape() {
    let mut counts = BTreeMap::new();
    for message in recorded_output() {
        *counts.entry(label(&message)).or_insert(0) += 1;
    }

    let expected: BTreeMap<String, i32> = [
        ("assistant", 3),
        ("control_request:can_use_tool", 1),
        ("control_response:success", 1),
        ("rate_limit", 1),
        ("result:success", 2),
        ("stream:content_block_delta", 3),
        ("stream:content_block_start", 3),
        ("stream:content_block_stop", 3),
        ("stream:message_delta", 3),
        ("stream:message_start", 3),
        ("stream:message_stop", 3),
        ("system:init", 2),
        ("system:status", 3),
        ("user", 1),
    ]
    .into_iter()
    .map(|(label, count)| (label.to_string(), count))
    .collect();
    assert_eq!(counts, expected);
}

#[test]
fn decodes_the_host_permission_prompt() {
    let request = recorded_output()
        .into_iter()
        .find_map(|message| match message {
            OutputMessage::ControlRequest(request) => Some(request),
            _ => None,
        })
        .expect("recorded permission prompt");

    assert_eq!(
        request,
        InboundControlRequest {
            request_id: PERMISSION_REQUEST_ID.to_string(),
            request: HostRequest::CanUseTool(PermissionRequest {
                tool_name: "Write".to_string(),
                tool_use_id: "toolu_017o6ozQVXJRs495dsEJQK3d".to_string(),
                input: json!({"file_path": "/workspace/project/notes.txt", "content": "azel"}),
                display_name: Some("Write".to_string()),
                description: Some("notes.txt".to_string()),
                permission_suggestions: vec![
                    json!({"type": "setMode", "mode": "acceptEdits", "destination": "session"})
                ],
                blocked_path: None,
                decision_reason: None,
            }),
        }
    );
}

#[test]
fn decodes_models_from_the_initialize_reply() {
    let payload = recorded_output()
        .into_iter()
        .find_map(|message| match message {
            OutputMessage::ControlResponse(ControlResponse::Success {
                request_id,
                response,
            }) if request_id == "init-1" => Some(response),
            _ => None,
        })
        .expect("recorded initialize reply");
    let reply = InitializeResponse::deserialize(&payload).expect("initialize reply decodes");

    let haiku = reply
        .models
        .iter()
        .find(|model| model.value == "haiku")
        .expect("haiku is listed");
    assert_eq!(
        haiku,
        &ModelInfo {
            value: "haiku".to_string(),
            display_name: "Haiku 5.5".to_string(),
            description: "Fastest for quick answers".to_string(),
            supports_effort: true,
            supported_effort_levels: ["low", "medium", "high", "xhigh", "max"]
                .map(String::from)
                .to_vec(),
            resolved_model: Some("claude-haiku-5-5".to_string()),
            supports_fast_mode: false,
        }
    );
    assert_eq!(
        (
            reply.claude_code_version.as_deref(),
            reply.current_permission_mode
        ),
        (Some("2.1.332"), Some(PermissionMode::Default))
    );
}

#[test]
fn reports_each_turn_and_its_streamed_text() {
    let messages = recorded_output();
    let results: Vec<(String, bool, u32, Option<String>)> = messages
        .iter()
        .filter_map(|message| match message {
            OutputMessage::Result(result) => Some((
                result.subtype.clone(),
                result.is_error,
                result.num_turns,
                result.result.clone(),
            )),
            _ => None,
        })
        .collect();
    let streamed_text: String = messages
        .iter()
        .filter_map(|message| match message {
            OutputMessage::StreamEvent(StreamEvent {
                event:
                    StreamEventPayload::ContentBlockDelta {
                        delta: ContentDelta::Text(text),
                        ..
                    },
                ..
            }) => Some(text.as_str()),
            _ => None,
        })
        .collect();

    assert_eq!(
        results,
        vec![
            ("success".to_string(), false, 2, Some("done".to_string())),
            ("success".to_string(), false, 1, Some("4".to_string())),
        ]
    );
    assert_eq!(streamed_text, "done4");
}

#[test]
fn streamed_tool_input_matches_the_final_tool_call() {
    let messages = recorded_output();
    let streamed: String = messages
        .iter()
        .filter_map(|message| match message {
            OutputMessage::StreamEvent(StreamEvent {
                event:
                    StreamEventPayload::ContentBlockDelta {
                        delta: ContentDelta::InputJson(fragment),
                        ..
                    },
                ..
            }) => Some(fragment.as_str()),
            _ => None,
        })
        .collect();
    let final_input = messages
        .iter()
        .find_map(|message| match message {
            OutputMessage::Assistant(assistant) => {
                assistant
                    .message
                    .content
                    .iter()
                    .find_map(|block| match block {
                        ContentBlock::ToolUse { input, .. } => Some(input.clone()),
                        _ => None,
                    })
            }
            _ => None,
        })
        .expect("recorded tool call");

    assert_eq!(
        serde_json::from_str::<Value>(&streamed).expect("streamed input is JSON"),
        final_input
    );
}

#[test]
fn input_serializes_like_the_recorded_session() {
    let ours: Vec<Value> = [
        InputMessage::ControlRequest {
            request_id: "init-1".to_string(),
            request: ClaudeRequest::Initialize {},
        },
        InputMessage::user_text(
            "Use the Write tool to create notes.txt containing the word azel. Then reply with the single word: done.",
        ),
        InputMessage::ControlResponse {
            response: HostResponse::Success {
                request_id: PERMISSION_REQUEST_ID.to_string(),
                response: PermissionDecision::Allow {
                    updated_input: json!({"file_path": "/workspace/project/notes.txt", "content": "azel"}),
                    updated_permissions: Vec::new(),
                },
            },
        },
        InputMessage::user_text("What is 2+2? Reply with only the number."),
    ]
    .iter()
    .map(|message| {
        serde_json::from_str(&message.to_line().expect("serializes")).expect("valid JSON")
    })
    .collect();
    let recorded: Vec<Value> = INPUT
        .lines()
        .map(|line| serde_json::from_str(line).expect("recorded input is JSON"))
        .collect();

    assert_eq!(ours, recorded);
}

#[test]
fn unknown_and_reshaped_messages_are_kept_verbatim() {
    assert_eq!(
        OutputMessage::parse_line(r#"{"type":"brand_new","value":1}"#).expect("JSON"),
        OutputMessage::Unrecognized(Unrecognized {
            kind: "brand_new".to_string(),
            reason: UnrecognizedReason::UnknownType,
            raw: json!({"type": "brand_new", "value": 1}),
        })
    );
    assert!(matches!(
        OutputMessage::parse_line(r#"{"type":"result","subtype":"success"}"#).expect("JSON"),
        OutputMessage::Unrecognized(Unrecognized {
            reason: UnrecognizedReason::Malformed(_),
            ..
        })
    ));
    assert!(OutputMessage::parse_line("not json").is_err());
    assert!(OutputMessage::parse_line("[1, 2]").is_err());
}

#[test]
fn unknown_content_blocks_do_not_break_a_message() {
    let line = json!({
        "type": "assistant",
        "session_id": "session",
        "uuid": "uuid",
        "message": {
            "id": "message",
            "model": "claude-haiku-5-5",
            "content": [{"type": "future_block", "value": 1}, {"type": "text", "text": "hi"}],
        },
    })
    .to_string();

    let OutputMessage::Assistant(assistant) = OutputMessage::parse_line(&line).expect("JSON")
    else {
        panic!("expected an assistant message");
    };
    assert_eq!(
        assistant.message.content,
        vec![
            ContentBlock::Other {
                kind: "future_block".to_string(),
                raw: json!({"type": "future_block", "value": 1}),
            },
            ContentBlock::Text {
                text: "hi".to_string()
            },
        ]
    );
}

#[test]
fn permission_modes_keep_unknown_names() {
    let modes: Vec<PermissionMode> =
        serde_json::from_str(r#"["default", "acceptEdits", "auto", "laterMode"]"#)
            .expect("modes decode");

    assert_eq!(
        modes,
        vec![
            PermissionMode::Default,
            PermissionMode::AcceptEdits,
            PermissionMode::Auto,
            PermissionMode::Other("laterMode".to_string()),
        ]
    );
    assert_eq!(
        serde_json::to_string(&modes).expect("modes encode"),
        r#"["default","acceptEdits","auto","laterMode"]"#
    );
}

#[test]
fn status_messages_report_permission_mode_changes() {
    let lines = [
        r#"{"type":"system","subtype":"status","status":"requesting","session_id":"s","uuid":"u1"}"#,
        r#"{"type":"system","subtype":"status","status":null,"permissionMode":"plan","session_id":"s","uuid":"u2"}"#,
    ];
    let decoded: Vec<OutputMessage> = lines
        .iter()
        .map(|line| OutputMessage::parse_line(line).expect("status decodes"))
        .collect();

    assert_eq!(
        decoded,
        vec![
            OutputMessage::System(SystemMessage::Status {
                session_id: "s".to_string(),
                status: Some("requesting".to_string()),
                permission_mode: None,
            }),
            OutputMessage::System(SystemMessage::Status {
                session_id: "s".to_string(),
                status: None,
                permission_mode: Some(PermissionMode::Plan),
            }),
        ]
    );
}
