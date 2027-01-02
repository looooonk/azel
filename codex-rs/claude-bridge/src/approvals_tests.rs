use super::*;
use pretty_assertions::assert_eq;
use serde_json::json;

fn cwd() -> AbsolutePathBuf {
    AbsolutePathBuf::try_from(std::path::PathBuf::from("/work")).expect("absolute path")
}

fn request(tool: &str, input: Value, suggestions: Vec<Value>) -> PermissionRequest {
    serde_json::from_value(json!({
        "tool_name": tool,
        "tool_use_id": "toolu_1",
        "input": input,
        "description": "Explains why",
        "permission_suggestions": suggestions,
    }))
    .expect("a permission request")
}

fn prompt(kind: PromptKind, input: Value, suggestions: Vec<Value>) -> Prompt {
    Prompt {
        claude_request_id: "claude-1".to_string(),
        tool_name: "Bash".to_string(),
        kind,
        input,
        suggestions,
    }
}

#[test]
fn a_shell_command_asks_like_a_codex_command() {
    let suggestion =
        json!({"type": "addRules", "rules": [{"toolName": "Bash", "ruleContent": "ls:*"}]});
    let mut shell = request("Bash", json!({"command": "ls"}), vec![suggestion]);
    shell.decision_reason = Some("Shell command could not be checked".to_string());
    let (request, kind) = present(
        RequestId::String("claude-request-1".to_string()),
        &shell,
        "thread",
        "turn",
        &cwd(),
        /*started_at_ms*/ 5,
    );
    let ServerRequest::CommandExecutionRequestApproval { params, .. } = request else {
        panic!("expected a command approval");
    };
    assert_eq!(
        (
            kind,
            params.command,
            params.reason,
            params.approval_id,
            params.available_decisions
        ),
        (
            PromptKind::Command,
            Some("ls".to_string()),
            Some("Explains why\n\nShell command could not be checked".to_string()),
            None,
            Some(vec![
                CommandExecutionApprovalDecision::Accept,
                CommandExecutionApprovalDecision::AcceptForSession,
                CommandExecutionApprovalDecision::Decline,
                CommandExecutionApprovalDecision::Cancel,
            ]),
        )
    );
}

#[test]
fn other_tools_are_named_in_their_approval() {
    let (request, _) = present(
        RequestId::String("claude-request-1".to_string()),
        &request(
            "WebFetch",
            json!({"url": "https://example.com"}),
            Vec::new(),
        ),
        "thread",
        "turn",
        &cwd(),
        /*started_at_ms*/ 5,
    );
    let ServerRequest::CommandExecutionRequestApproval { params, .. } = request else {
        panic!("expected a command approval");
    };
    assert_eq!(
        (params.command, params.approval_id),
        (
            Some("https://example.com".to_string()),
            Some(format!("{TOOL_APPROVAL_PREFIX}WebFetch"))
        )
    );
}

#[test]
fn approving_for_the_session_keeps_claude_codes_rule_suggestion() {
    let suggestion =
        json!({"type": "addRules", "rules": [{"toolName": "Bash", "ruleContent": "ls:*"}]});
    let answer = answer(
        &prompt(
            PromptKind::Command,
            json!({"command": "ls"}),
            vec![suggestion.clone()],
        ),
        json!({"decision": "acceptForSession"}),
    )
    .expect("a valid answer");
    assert_eq!(
        answer,
        Answer {
            decision: PermissionDecision::Allow {
                updated_input: json!({"command": "ls"}),
                updated_permissions: vec![suggestion],
            },
            permission_mode: None,
        }
    );
}

#[test]
fn declining_and_interrupting_stop_the_turn() {
    let answer = answer(
        &prompt(
            PromptKind::FileChange,
            json!({"file_path": "/work/a"}),
            Vec::new(),
        ),
        json!({"decision": "cancel"}),
    )
    .expect("a valid answer");
    assert_eq!(
        answer.decision,
        PermissionDecision::Deny {
            message: DECLINED.to_string(),
            interrupt: true,
        }
    );
}

#[test]
fn question_answers_are_keyed_by_question_text() {
    let input = json!({"questions": [
        {"question": "Which file?", "header": "File", "options": [{"label": "a.py", "description": ""}], "multiSelect": false},
        {"question": "Which checks?", "header": "Checks", "options": [], "multiSelect": true},
    ]});
    let (request, kind) = present(
        RequestId::String("claude-request-1".to_string()),
        &request("AskUserQuestion", input.clone(), Vec::new()),
        "thread",
        "turn",
        &cwd(),
        /*started_at_ms*/ 5,
    );
    let ServerRequest::ToolRequestUserInput { params, .. } = request else {
        panic!("expected a question");
    };
    assert_eq!(
        params
            .questions
            .iter()
            .map(|question| question.id.clone())
            .collect::<Vec<_>>(),
        // A question that takes several answers says so in its ID.
        vec![
            "q0".to_string(),
            format!("{MULTI_SELECT_QUESTION_PREFIX}q1")
        ]
    );
    let answer = answer(
        &prompt(kind, input.clone(), Vec::new()),
        json!({"answers": {"q0": {"answers": ["a.py"]}, "claude-multi:q1": {"answers": ["lint", "tests"]}}}),
    )
    .expect("a valid answer");
    let mut expected = input;
    expected["answers"] = json!({"Which file?": "a.py", "Which checks?": "lint, tests"});
    assert_eq!(
        answer.decision,
        PermissionDecision::Allow {
            updated_input: expected,
            updated_permissions: Vec::new(),
        }
    );
}

#[test]
fn approving_a_plan_can_switch_to_accepting_edits() {
    let plan = prompt(
        PromptKind::PlanExit,
        json!({"plan": "1. Do it"}),
        Vec::new(),
    );
    let accepted = answer(
        &plan,
        json!({"answers": {"plan": {"answers": [PLAN_ACCEPT_EDITS]}}}),
    )
    .expect("a valid answer");
    assert_eq!(
        accepted.permission_mode,
        Some(azel_claude_code::protocol::PermissionMode::AcceptEdits)
    );
    let feedback = answer(
        &plan,
        json!({"answers": {"plan": {"answers": ["Use smaller steps"]}}}),
    )
    .expect("a valid answer");
    assert_eq!(
        (feedback.decision, feedback.permission_mode),
        (
            PermissionDecision::Deny {
                message: "The user wants to keep planning. Their feedback: Use smaller steps"
                    .to_string(),
                interrupt: false,
            },
            None,
        )
    );
}

#[test]
fn only_azel_prompt_ids_belong_to_claude_code() {
    assert_eq!(
        [
            is_claude_request(&RequestId::String(format!("{CLAUDE_REQUEST_PREFIX}1"))),
            is_claude_request(&RequestId::String("app-shell-1".to_string())),
            is_claude_request(&RequestId::Integer(1)),
        ],
        [true, false, false]
    );
}
