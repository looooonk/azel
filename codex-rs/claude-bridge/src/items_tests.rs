use super::*;
use pretty_assertions::assert_eq;
use serde_json::json;

fn cwd() -> AbsolutePathBuf {
    AbsolutePathBuf::try_from(std::path::PathBuf::from("/work")).expect("absolute path")
}

fn call(name: &str, input: Value) -> ToolCall {
    ToolCall {
        id: "toolu_1".to_string(),
        name: name.to_string(),
        input,
    }
}

fn outcome<'a>(content: &'a Value, is_error: bool, structured: Option<&'a Value>) -> Progress<'a> {
    Progress::Finished(ToolOutcome {
        content,
        is_error,
        structured,
    })
}

#[test]
fn a_shell_command_reports_its_output_and_exit_status() {
    let bash = call(
        "Bash",
        json!({"command": "echo hi", "description": "Say hi"}),
    );
    let structured = json!({"stdout": "hi", "stderr": "", "interrupted": false});
    let output = json!("hi");
    let item = tool_item(&bash, &cwd(), outcome(&output, false, Some(&structured)));
    assert_eq!(
        item,
        ThreadItemPayload::CommandExecution {
            sandbox_type: None,
            model_context: None,
            id: "toolu_1".to_string(),
            plugin_id: None,
            script_path: None,
            command: "echo hi".to_string(),
            cwd: cwd().into(),
            process_id: None,
            source: CommandExecutionSource::Agent,
            status: CommandExecutionStatus::Completed,
            command_actions: Vec::new(),
            aggregated_output: Some("hi".to_string()),
            exit_code: Some(0),
            duration_ms: None,
        }
    );
}

#[test]
fn a_denied_command_is_declined_not_failed() {
    let bash = call("Bash", json!({"command": "rm -rf build"}));
    let denied = json!("Permission to use Bash has been denied.");
    let ThreadItemPayload::CommandExecution {
        status, exit_code, ..
    } = tool_item(&bash, &cwd(), outcome(&denied, true, None))
    else {
        panic!("expected a command item");
    };
    assert_eq!(
        (status, exit_code),
        (CommandExecutionStatus::Declined, None)
    );
}

#[test]
fn an_edit_shows_claude_codes_patch_as_a_unified_diff() {
    let edit = call(
        "Edit",
        json!({"file_path": "/work/calc.py", "old_string": "one", "new_string": "two"}),
    );
    let structured = json!({
        "filePath": "/work/calc.py",
        "structuredPatch": [{"oldStart": 3, "oldLines": 1, "newStart": 3, "newLines": 1, "lines": ["-one", "+two"]}],
    });
    let output = json!("ok");
    let item = tool_item(&edit, &cwd(), outcome(&output, false, Some(&structured)));
    assert_eq!(
        item,
        ThreadItemPayload::FileChange {
            id: "toolu_1".to_string(),
            changes: vec![FileUpdateChange {
                path: "/work/calc.py".to_string(),
                kind: PatchChangeKind::Update { move_path: None },
                diff: "@@ -3,1 +3,1 @@\n-one\n+two\n".to_string(),
            }],
            status: PatchApplyStatus::Completed,
        }
    );
}

#[test]
fn a_new_file_is_an_addition_with_its_content() {
    let write = call(
        "Write",
        json!({"file_path": "/work/notes.txt", "content": "hello\n"}),
    );
    let ThreadItemPayload::FileChange {
        changes, status, ..
    } = tool_item(&write, &cwd(), Progress::Running)
    else {
        panic!("expected a file change");
    };
    assert_eq!(
        (changes, status),
        (
            vec![FileUpdateChange {
                path: "/work/notes.txt".to_string(),
                kind: PatchChangeKind::Add,
                diff: "hello\n".to_string(),
            }],
            PatchApplyStatus::InProgress,
        )
    );
}

#[test]
fn reads_and_searches_are_exploration_actions() {
    let read = call("Read", json!({"file_path": "/work/src/calc.py"}));
    let ThreadItemPayload::CommandExecution {
        command,
        command_actions,
        ..
    } = tool_item(&read, &cwd(), Progress::Running)
    else {
        panic!("expected a command item");
    };
    assert_eq!(
        (command, command_actions),
        (
            "Read(src/calc.py)".to_string(),
            vec![CommandAction::Read {
                command: "Read(src/calc.py)".to_string(),
                name: "calc.py".to_string(),
                path: AbsolutePathBuf::try_from(std::path::PathBuf::from("/work/src/calc.py"))
                    .expect("absolute path")
                    .into(),
            }],
        )
    );

    let grep = call("Grep", json!({"pattern": "fn add", "path": "/work/src"}));
    let ThreadItemPayload::CommandExecution {
        command_actions, ..
    } = tool_item(&grep, &cwd(), Progress::Running)
    else {
        panic!("expected a command item");
    };
    assert_eq!(
        command_actions,
        vec![CommandAction::Search {
            command: "Grep(fn add)".to_string(),
            query: Some("fn add".to_string()),
            path: Some("src".to_string()),
        }]
    );
}

#[test]
fn mcp_tools_name_their_server() {
    let tool = call("mcp__github__list_issues", json!({"repo": "azel"}));
    let ThreadItemPayload::McpToolCall {
        server,
        tool,
        status,
        ..
    } = tool_item(&tool, &cwd(), Progress::Running)
    else {
        panic!("expected an MCP item");
    };
    assert_eq!(
        (server, tool, status),
        (
            "github".to_string(),
            "list_issues".to_string(),
            McpToolCallStatus::InProgress
        )
    );
}

#[test]
fn a_plan_proposal_is_a_plan_item() {
    let exit = call("ExitPlanMode", json!({"plan": "1. Add tests\n2. Ship"}));
    assert_eq!(
        tool_item(&exit, &cwd(), Progress::Running),
        ThreadItemPayload::Plan {
            id: "toolu_1".to_string(),
            text: "1. Add tests\n2. Ship".to_string(),
        }
    );
}

#[test]
fn web_search_keeps_source_links_when_the_search_completes() {
    let search = call("WebSearch", json!({"query": "rust book"}));
    let hits =
        json!({"results": [{"title": "The Book", "url": "https://doc.rust-lang.org/book/"}]});
    let text = json!("Search completed");
    let ThreadItemPayload::WebSearch(item) =
        tool_item(&search, &cwd(), outcome(&text, false, Some(&hits)))
    else {
        panic!("expected web search");
    };
    assert_eq!(item.results, hits["results"].as_array().cloned());
}
