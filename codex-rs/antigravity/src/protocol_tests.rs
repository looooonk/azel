//! Decodes messages recorded from `agy acp` 1.5.26.

use super::*;
use pretty_assertions::assert_eq;

const NEW_SESSION: &str = include_str!("../tests/fixtures/1.5.26/session_new.jsonl");
const READ_EDIT: &str = include_str!("../tests/fixtures/1.5.26/turn_read_edit.jsonl");
const DENIED: &str = include_str!("../tests/fixtures/1.5.26/turn_denied_command.jsonl");
const LOAD: &str = include_str!("../tests/fixtures/1.5.26/session_load.jsonl");
const CANCELLED: &str = include_str!("../tests/fixtures/1.5.26/turn_cancelled.jsonl");

fn messages(fixture: &str) -> Vec<Value> {
    fixture
        .lines()
        .map(|line| serde_json::from_str(line).expect("fixture line is JSON"))
        .collect()
}

fn updates(fixture: &str) -> Vec<SessionUpdate> {
    messages(fixture)
        .into_iter()
        .filter(|message| message["method"] == method::SESSION_UPDATE)
        .map(|message| {
            SessionNotification::from_params(message["params"].clone())
                .expect("session/update params")
                .update
        })
        .collect()
}

#[test]
fn reads_the_settings_a_new_session_offers() {
    let message = &messages(NEW_SESSION)[0];
    let response: SessionResponse = serde_json::from_value(message["result"].clone()).unwrap();
    let ids: Vec<&str> = response
        .config_options
        .iter()
        .map(|o| o.id.as_str())
        .collect();
    assert_eq!(ids, [MODEL_OPTION, THOUGHT_LEVEL_OPTION, MODE_OPTION]);
    let model = config_option(&response.config_options, MODEL_OPTION).unwrap();
    assert_eq!(model.current(), Some("gemini-4-neon"));
    assert!(
        model
            .options
            .iter()
            .any(|choice| choice.value == "gemini-4-hydrogen" && choice.name == "Gemini 4 Hydrogen")
    );
    let levels: Vec<&str> = config_option(&response.config_options, THOUGHT_LEVEL_OPTION)
        .unwrap()
        .options
        .iter()
        .map(|choice| choice.value.as_str())
        .collect();
    assert_eq!(levels, ["low", "medium", "high", "xhigh"]);
    let models = response.models.unwrap();
    assert_eq!(
        models.current_model_id.as_deref(),
        Some("gemini-4-neon-high")
    );
    assert!(
        models
            .available_models
            .iter()
            .any(|info| info.model_id == "gemini-4-hydrogen-medium")
    );
    assert_eq!(
        response.modes.unwrap().current_mode_id.as_deref(),
        Some("default")
    );
}

#[test]
fn reads_every_update_of_a_turn_that_reads_and_edits() {
    let updates = updates(READ_EDIT);
    assert!(!updates.contains(&SessionUpdate::Other));
    let edit = updates
        .iter()
        .filter_map(|update| match update {
            SessionUpdate::ToolCallUpdate(call) if call.status() == ToolCallStatus::Completed => {
                Some(call)
            }
            _ => None,
        })
        .find(|call| call.kind() == ToolKind::Edit)
        .unwrap();
    assert_eq!(
        edit.content,
        Some(vec![ToolCallContent::Diff {
            path: "/workspace/project/fixture.txt".to_string(),
            old_text: Some("hello fixture\n".to_string()),
            new_text: "hello azel\n".to_string(),
        }])
    );
    assert_eq!(edit.name.as_deref(), Some("edit_file"));
    let text: String = updates
        .iter()
        .filter_map(|update| match update {
            SessionUpdate::AgentMessageChunk { content, .. } => content.text(),
            _ => None,
        })
        .collect();
    assert_eq!(
        text,
        "Updated [fixture.txt](file:///workspace/project/fixture.txt#L1) from `hello fixture` to `hello azel`."
    );
}

#[test]
fn reads_a_permission_request_and_its_options() {
    let request = messages(READ_EDIT)
        .into_iter()
        .find(|message| message["method"] == method::SESSION_REQUEST_PERMISSION)
        .unwrap();
    assert_eq!(request["id"], "1");
    let request: RequestPermission = serde_json::from_value(request["params"].clone()).unwrap();
    let options: Vec<(&str, &str)> = request
        .options
        .iter()
        .map(|option| (option.option_id.as_str(), option.kind.as_str()))
        .collect();
    assert_eq!(options, [("allow", "allow_once"), ("deny", "reject_once")]);
    assert_eq!(request.tool_call.kind(), ToolKind::Edit);
    assert_eq!(request.tool_call.status(), ToolCallStatus::Pending);
}

#[test]
fn reads_a_denied_command() {
    let failed = updates(DENIED)
        .into_iter()
        .filter_map(|update| match update {
            SessionUpdate::ToolCallUpdate(call) => Some(call),
            _ => None,
        })
        .next_back()
        .unwrap();
    assert_eq!(failed.kind(), ToolKind::Execute);
    assert_eq!(failed.status(), ToolCallStatus::Failed);
    assert_eq!(
        failed.raw_input.unwrap()["CommandLine"],
        Value::String("echo hi > out.txt".to_string())
    );
}

#[test]
fn reads_the_history_a_load_replays() {
    let kinds: Vec<&str> = updates(LOAD)
        .iter()
        .map(|update| match update {
            SessionUpdate::UserMessageChunk { .. } => "user",
            SessionUpdate::AgentMessageChunk { .. } => "agent",
            SessionUpdate::ToolCall(_) => "tool",
            _ => "other",
        })
        .collect();
    assert_eq!(kinds, ["user", "tool", "tool", "agent"]);
}

#[test]
fn reads_why_turns_stopped() {
    let stops: Vec<StopReason> = [READ_EDIT, CANCELLED]
        .into_iter()
        .flat_map(messages)
        .filter(|message| message["result"]["stopReason"].is_string())
        .map(|message| {
            serde_json::from_value::<PromptResponse>(message["result"].clone())
                .unwrap()
                .stop()
        })
        .collect();
    assert_eq!(stops, [StopReason::EndTurn, StopReason::Cancelled]);
}

#[test]
fn unknown_updates_and_content_degrade_instead_of_failing() {
    let notification = SessionNotification::from_params(serde_json::json!({
        "sessionId": "s",
        "update": {"sessionUpdate": "brand_new_update", "anything": 1},
    }))
    .unwrap();
    assert_eq!(notification.update, SessionUpdate::Other);
    let call: ToolCall = serde_json::from_value(serde_json::json!({
        "toolCallId": "t",
        "content": [{"type": "terminal", "terminalId": "x"}, {"type": "hologram"}],
    }))
    .unwrap();
    assert_eq!(
        call.content,
        Some(vec![ToolCallContent::Other, ToolCallContent::Other])
    );
}

#[test]
fn merges_tool_call_updates() {
    let mut call = ToolCall {
        tool_call_id: "t".to_string(),
        title: Some("echo hi".to_string()),
        kind: Some("execute".to_string()),
        status: Some("pending".to_string()),
        ..ToolCall::default()
    };
    call.merge(ToolCall {
        tool_call_id: "t".to_string(),
        status: Some("completed".to_string()),
        raw_output: Some(Value::String("hi".to_string())),
        ..ToolCall::default()
    });
    assert_eq!(
        call,
        ToolCall {
            tool_call_id: "t".to_string(),
            title: Some("echo hi".to_string()),
            kind: Some("execute".to_string()),
            status: Some("completed".to_string()),
            raw_output: Some(Value::String("hi".to_string())),
            ..ToolCall::default()
        }
    );
}
