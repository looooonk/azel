use super::*;
use pretty_assertions::assert_eq;

fn request(line: &str) -> RequestPermission {
    let message: Value = serde_json::from_str(line).unwrap();
    serde_json::from_value(message["params"].clone()).unwrap()
}

/// Permission requests as agy 1.5.26 sends them.
fn fixture_request(file: &str) -> RequestPermission {
    let line = match file {
        "command" => {
            r#"{"jsonrpc":"2.0","method":"session/request_permission","params":{"sessionId":"00000000-0000-4000-8000-000000000002","toolCall":{"sessionUpdate":"tool_call","toolCallId":"call_3","name":"run_command","status":"pending","kind":"execute","title":"echo hi > out.txt","rawInput":{"CommandLine":"echo hi > out.txt","WaitMsBeforeAsync":5000,"toolSummary":"Write hi to out.txt"}},"options":[{"optionId":"allow","name":"Allow","kind":"allow_once"},{"optionId":"deny","name":"Deny","kind":"reject_once"}]},"id":"1"}"#
        }
        _ => {
            r#"{"jsonrpc":"2.0","method":"session/request_permission","params":{"sessionId":"00000000-0000-4000-8000-000000000001","toolCall":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"edit_file","status":"pending","kind":"edit","title":"File fixture.txt","locations":[{"path":"/workspace/project/fixture.txt"}],"rawInput":{"Path":"/workspace/project/fixture.txt","Replacement":"hello azel","Target":"hello fixture"},"content":[{"type":"diff","path":"/workspace/project/fixture.txt","newText":"hello azel","oldText":"hello fixture"}]},"options":[{"optionId":"allow","name":"Allow","kind":"allow_once"},{"optionId":"deny","name":"Deny","kind":"reject_once"}]},"id":"1"}"#
        }
    };
    request(line)
}

fn cwd() -> AbsolutePathBuf {
    AbsolutePathBuf::from_absolute_path("/workspace/project").unwrap()
}

fn prompt(request: &RequestPermission, kind: PromptKind) -> Prompt {
    Prompt {
        thread_id: request.session_id.clone(),
        acp_request_id: Value::String("1".to_string()),
        tool_call_id: request.tool_call.tool_call_id.clone(),
        review: reviewable_tool(request),
        kind,
        options: request.options.clone(),
    }
}

#[test]
fn delegated_review_requires_single_use_choices_and_complete_input() {
    for fixture in ["command", "file"] {
        let mut request = fixture_request(fixture);
        let (tool, input) = reviewable_tool(&request).unwrap();
        assert_eq!(Some(tool), request.tool_call.name);
        assert_eq!(Some(input), request.tool_call.raw_input);
        request.options[0].kind = "allow_always".to_string();
        assert_eq!(reviewable_tool(&request), None);
        request.options[0].kind = "allow_once".to_string();
        request.options[1].kind = "reject_always".to_string();
        assert_eq!(reviewable_tool(&request), None);
    }
}

#[test]
fn asks_about_a_command_with_its_command_line_and_summary() {
    let request = fixture_request("command");
    let id = RequestId::String(format!("{ANTIGRAVITY_REQUEST_PREFIX}1"));
    assert!(is_antigravity_request(&id));
    let (server_request, kind) = present(id, &request, "turn", &cwd(), 5);
    assert_eq!(kind, PromptKind::Command);
    let ServerRequest::CommandExecutionRequestApproval { params, .. } = server_request else {
        panic!("expected a command approval");
    };
    assert_eq!(
        (
            params.command.as_deref(),
            params.reason.as_deref(),
            params.approval_id,
            params.available_decisions
        ),
        (
            Some("echo hi > out.txt"),
            Some("Write hi to out.txt"),
            None,
            Some(vec![
                CommandExecutionApprovalDecision::Accept,
                CommandExecutionApprovalDecision::Decline,
                CommandExecutionApprovalDecision::Cancel,
            ])
        )
    );
}

#[test]
fn asks_about_an_edit_as_a_file_change() {
    let request = fixture_request("edit");
    let (server_request, kind) = present(
        RequestId::String("antigravity-request-2".to_string()),
        &request,
        "turn",
        &cwd(),
        5,
    );
    assert_eq!(kind, PromptKind::FileChange);
    assert!(matches!(
        server_request,
        ServerRequest::FileChangeRequestApproval { params, .. } if params.item_id == "call_2"
    ));
}

#[test]
fn answers_with_the_option_antigravity_offered() {
    let request = fixture_request("command");
    let prompt = prompt(&request, PromptKind::Command);
    let answer_with =
        |decision: &str| answer(&prompt, serde_json::json!({"decision": decision})).unwrap();
    assert_eq!(
        [
            answer_with("accept"),
            answer_with("decline"),
            answer_with("cancel")
        ],
        [
            Answer {
                outcome: PermissionOutcome::Selected("allow".to_string()),
                declined: false,
                cancel_turn: false,
            },
            Answer {
                outcome: PermissionOutcome::Selected("deny".to_string()),
                declined: true,
                cancel_turn: false,
            },
            Answer {
                outcome: PermissionOutcome::Selected("deny".to_string()),
                declined: true,
                cancel_turn: true,
            },
        ]
    );
    assert_eq!(rejection(&prompt), answer_with("decline"));
}

#[test]
fn allows_once_when_session_approval_is_not_offered() {
    let request = fixture_request("edit");
    let prompt = prompt(&request, PromptKind::FileChange);
    assert_eq!(
        answer(&prompt, serde_json::json!({"decision": "acceptForSession"})).unwrap(),
        Answer {
            outcome: PermissionOutcome::Selected("allow".to_string()),
            declined: false,
            cancel_turn: false,
        }
    );
}
