use super::*;
use pretty_assertions::assert_eq;

fn call(value: serde_json::Value) -> ToolCall {
    serde_json::from_value(value).unwrap()
}

fn cwd() -> AbsolutePathBuf {
    AbsolutePathBuf::from_absolute_path("/workspace/project").unwrap()
}

#[test]
fn shows_a_command_with_its_command_line_and_output() {
    let call = call(serde_json::json!({
        "toolCallId": "call_1", "title": "Run command", "kind": "execute", "status": "completed",
        "rawInput": {"CommandLine": "ls -a", "Cwd": "/workspace/project"},
        "content": [{"type": "content", "content": {"type": "text", "text": ".\n..\nfixture.txt"}}]
    }));
    let item = tool_item(&call, &cwd(), Outcome::of(&call, /*declined*/ false));
    let ThreadItemPayload::CommandExecution {
        command,
        status,
        aggregated_output,
        exit_code,
        ..
    } = item
    else {
        panic!("expected a command, got {item:?}");
    };
    assert_eq!(
        (command, status, aggregated_output, exit_code),
        (
            "ls -a".to_string(),
            CommandExecutionStatus::Completed,
            Some(".\n..\nfixture.txt".to_string()),
            Some(0)
        )
    );
}

#[test]
fn shows_a_denied_command_as_declined() {
    let call = call(serde_json::json!({
        "toolCallId": "call_2", "title": "Run command", "kind": "execute", "status": "failed",
        "rawInput": {"CommandLine": "rm fixture.txt"},
        "rawOutput": "user denied permission"
    }));
    let ThreadItemPayload::CommandExecution { status, .. } =
        tool_item(&call, &cwd(), Outcome::of(&call, /*declined*/ true))
    else {
        panic!("expected a command");
    };
    assert_eq!(status, CommandExecutionStatus::Declined);
}

#[test]
fn shows_a_read_as_an_exploration_step() {
    let call = call(serde_json::json!({
        "toolCallId": "call_3", "title": "Read fixture.txt", "kind": "read", "status": "in_progress",
        "locations": [{"path": "/workspace/project/notes/fixture.txt"}]
    }));
    let ThreadItemPayload::CommandExecution {
        command,
        command_actions,
        aggregated_output,
        ..
    } = tool_item(&call, &cwd(), Outcome::Running)
    else {
        panic!("expected a command");
    };
    assert_eq!(
        (command, command_actions, aggregated_output),
        (
            "Read(notes/fixture.txt)".to_string(),
            vec![CommandAction::Read {
                command: "Read(notes/fixture.txt)".to_string(),
                name: "fixture.txt".to_string(),
                path: AbsolutePathBuf::from_absolute_path("/workspace/project/notes/fixture.txt")
                    .unwrap()
                    .into(),
            }],
            None
        )
    );
}

#[test]
fn shows_an_edit_as_a_unified_diff() {
    let call = call(serde_json::json!({
        "toolCallId": "call_4", "title": "Edit fixture.txt", "kind": "edit", "status": "completed",
        "content": [{"type": "diff", "path": "/workspace/project/fixture.txt",
                     "oldText": "alpha\nbeta\n", "newText": "alpha\ngamma\n"}]
    }));
    assert!(changes_files(&call) && has_diff(&call));
    assert_eq!(
        tool_item(&call, &cwd(), Outcome::Completed),
        ThreadItemPayload::FileChange {
            id: "call_4".to_string(),
            changes: vec![FileUpdateChange {
                path: "/workspace/project/fixture.txt".to_string(),
                kind: PatchChangeKind::Update { move_path: None },
                diff: "@@ -1,2 +1,2 @@\n alpha\n-beta\n+gamma\n".to_string(),
            }],
            status: PatchApplyStatus::Completed,
        }
    );
}

#[test]
fn shows_a_new_file_as_an_addition() {
    let call = call(serde_json::json!({
        "toolCallId": "call_5", "kind": "edit", "status": "pending",
        "content": [{"type": "diff", "path": "/workspace/project/new.txt", "newText": "hello\n"}]
    }));
    assert_eq!(
        tool_item(&call, &cwd(), Outcome::Running),
        ThreadItemPayload::FileChange {
            id: "call_5".to_string(),
            changes: vec![FileUpdateChange {
                path: "/workspace/project/new.txt".to_string(),
                kind: PatchChangeKind::Add,
                diff: "hello\n".to_string(),
            }],
            status: PatchApplyStatus::InProgress,
        }
    );
}

#[test]
fn shows_a_fetch_as_an_opened_page() {
    let call = call(serde_json::json!({
        "toolCallId": "call_6", "title": "Fetch", "kind": "fetch", "status": "completed",
        "rawInput": {"Url": "https://example.com/docs"}
    }));
    assert_eq!(
        tool_item(&call, &cwd(), Outcome::Completed),
        ThreadItemPayload::WebSearch(WebSearchItem {
            id: "call_6".to_string(),
            query: "https://example.com/docs".to_string(),
            action: Some(WebSearchAction::OpenPage {
                url: Some("https://example.com/docs".to_string())
            }),
            results: None,
        })
    );
}

#[test]
fn shows_other_tools_by_name_with_their_output() {
    let call = call(serde_json::json!({
        "toolCallId": "call_7", "title": "Browser", "kind": "other", "status": "completed",
        "name": "browser_subagent", "rawInput": {"Task": "check the page"},
        "rawOutput": {"result": "done"}
    }));
    assert_eq!(
        tool_item(&call, &cwd(), Outcome::Completed),
        ThreadItemPayload::DynamicToolCall {
            id: "call_7".to_string(),
            namespace: None,
            tool: "browser_subagent".to_string(),
            arguments: serde_json::json!({"Task": "check the page"}),
            status: DynamicToolCallStatus::Completed,
            content_items: Some(vec![DynamicToolCallOutputContentItem::InputText {
                text: r#"{"result":"done"}"#.to_string()
            }]),
            success: Some(true),
            duration_ms: None,
        }
    );
}
