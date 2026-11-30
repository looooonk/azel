//! Maps Claude Code tool calls onto Codex thread items, so the TUI renders both
//! harnesses with the same cards: commands, file changes, MCP calls, web
//! searches, and generic tools.

use codex_app_server_protocol::CommandExecutionSource;
use codex_app_server_protocol::CommandExecutionStatus;
use codex_app_server_protocol::DynamicToolCallOutputContentItem;
use codex_app_server_protocol::DynamicToolCallStatus;
use codex_app_server_protocol::FileUpdateChange;
use codex_app_server_protocol::McpToolCallResult;
use codex_app_server_protocol::McpToolCallStatus;
use codex_app_server_protocol::PatchApplyStatus;
use codex_app_server_protocol::PatchChangeKind;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::WebSearchAction;
use codex_app_server_protocol::WebSearchItem;
use codex_utils_absolute_path::AbsolutePathBuf;
use serde_json::Value;

/// A tool call the model made.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ToolCall {
    pub(crate) id: String,
    pub(crate) name: String,
    pub(crate) input: Value,
}

/// What a finished tool call returned.
#[derive(Debug, Clone, Copy)]
pub(crate) struct ToolOutcome<'a> {
    /// The `tool_result` content: a string or a list of content blocks.
    pub(crate) content: &'a Value,
    pub(crate) is_error: bool,
    /// Claude Code's structured result, such as the patch of an edit.
    pub(crate) structured: Option<&'a Value>,
}

/// Whether a tool call is still running.
#[derive(Debug, Clone, Copy)]
pub(crate) enum Progress<'a> {
    Running,
    Finished(ToolOutcome<'a>),
}

/// Tools whose calls change files.
pub(crate) fn is_file_tool(name: &str) -> bool {
    matches!(name, "Write" | "Edit" | "MultiEdit" | "NotebookEdit")
}

/// Builds the thread item that represents a tool call.
pub(crate) fn tool_item(
    call: &ToolCall,
    cwd: &AbsolutePathBuf,
    progress: Progress<'_>,
) -> ThreadItemPayload {
    match call.name.as_str() {
        "Bash" => command_item(call, cwd, progress),
        name if is_file_tool(name) => file_item(call, progress),
        name if name.starts_with("mcp__") => mcp_item(call, progress),
        "WebSearch" => web_search_item(call),
        _ => dynamic_item(call, progress),
    }
}

/// Flattens tool result content into display text.
pub(crate) fn result_text(content: &Value) -> String {
    match content {
        Value::String(text) => text.clone(),
        Value::Array(blocks) => blocks
            .iter()
            .filter_map(|block| block.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join("\n"),
        Value::Null => String::new(),
        other => other.to_string(),
    }
}

fn input_str<'a>(input: &'a Value, key: &str) -> &'a str {
    input.get(key).and_then(Value::as_str).unwrap_or_default()
}

fn was_declined(outcome: &ToolOutcome<'_>) -> bool {
    outcome.is_error && outcome.structured.is_none() && {
        let text = result_text(outcome.content).to_lowercase();
        text.contains("permission") && (text.contains("denied") || text.contains("declined"))
            || text.contains("rejected")
    }
}

fn command_item(
    call: &ToolCall,
    cwd: &AbsolutePathBuf,
    progress: Progress<'_>,
) -> ThreadItemPayload {
    let (status, aggregated_output, exit_code) = match progress {
        Progress::Running => (CommandExecutionStatus::InProgress, None, None),
        Progress::Finished(outcome) => {
            let structured = outcome.structured.filter(|value| value.is_object());
            let output = match structured {
                Some(result) => [input_str(result, "stdout"), input_str(result, "stderr")]
                    .into_iter()
                    .filter(|part| !part.is_empty())
                    .collect::<Vec<_>>()
                    .join("\n"),
                None => result_text(outcome.content),
            };
            let status = if was_declined(&outcome) {
                CommandExecutionStatus::Declined
            } else if outcome.is_error {
                CommandExecutionStatus::Failed
            } else {
                CommandExecutionStatus::Completed
            };
            let exit_code = match status {
                CommandExecutionStatus::Completed => Some(0),
                CommandExecutionStatus::Failed => Some(1),
                CommandExecutionStatus::InProgress | CommandExecutionStatus::Declined => None,
            };
            (status, Some(output), exit_code)
        }
    };
    ThreadItemPayload::CommandExecution {
        sandbox_type: None,
        model_context: None,
        id: call.id.clone(),
        plugin_id: None,
        script_path: None,
        command: input_str(&call.input, "command").to_string(),
        cwd: cwd.clone().into(),
        process_id: None,
        source: CommandExecutionSource::Agent,
        status,
        command_actions: Vec::new(),
        aggregated_output,
        exit_code,
        duration_ms: None,
    }
}

fn file_item(call: &ToolCall, progress: Progress<'_>) -> ThreadItemPayload {
    let path = [
        input_str(&call.input, "file_path"),
        input_str(&call.input, "notebook_path"),
    ]
    .into_iter()
    .find(|path| !path.is_empty())
    .unwrap_or_default()
    .to_string();
    let structured = match progress {
        Progress::Finished(outcome) => outcome.structured,
        Progress::Running => None,
    };
    let created = structured
        .and_then(|value| value.get("type"))
        .and_then(Value::as_str)
        == Some("create")
        || call.name == "Write" && structured.is_none();
    let (kind, diff) = if created {
        let content = structured
            .and_then(|value| value.get("content"))
            .or_else(|| call.input.get("content"))
            .and_then(Value::as_str)
            .unwrap_or_default();
        (PatchChangeKind::Add, content.to_string())
    } else {
        let diff = structured
            .and_then(|value| value.get("structuredPatch"))
            .and_then(Value::as_array)
            .filter(|hunks| !hunks.is_empty())
            .map(|hunks| unified_diff(hunks))
            .unwrap_or_else(|| input_diff(&call.input));
        (PatchChangeKind::Update { move_path: None }, diff)
    };
    let status = match progress {
        Progress::Running => PatchApplyStatus::InProgress,
        Progress::Finished(outcome) if was_declined(&outcome) => PatchApplyStatus::Declined,
        Progress::Finished(outcome) if outcome.is_error => PatchApplyStatus::Failed,
        Progress::Finished(_) => PatchApplyStatus::Completed,
    };
    ThreadItemPayload::FileChange {
        id: call.id.clone(),
        changes: vec![FileUpdateChange { path, kind, diff }],
        status,
    }
}

/// Renders Claude Code's structured patch hunks as a unified diff.
fn unified_diff(hunks: &[Value]) -> String {
    let number =
        |hunk: &Value, key: &str| hunk.get(key).and_then(Value::as_i64).unwrap_or_default();
    let mut diff = String::new();
    for hunk in hunks {
        diff.push_str(&format!(
            "@@ -{},{} +{},{} @@\n",
            number(hunk, "oldStart"),
            number(hunk, "oldLines"),
            number(hunk, "newStart"),
            number(hunk, "newLines"),
        ));
        for line in hunk
            .get("lines")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
        {
            diff.push_str(line.as_str().unwrap_or_default());
            diff.push('\n');
        }
    }
    diff
}

/// A best-effort diff from an edit's input, before Claude Code reports the patch.
fn input_diff(input: &Value) -> String {
    let edits: Vec<(&str, &str)> = match input.get("edits").and_then(Value::as_array) {
        Some(edits) => edits
            .iter()
            .map(|edit| (input_str(edit, "old_string"), input_str(edit, "new_string")))
            .collect(),
        None => vec![(
            input_str(input, "old_string"),
            input_str(input, "new_string"),
        )],
    };
    let mut diff = String::new();
    for (old, new) in edits {
        let old_lines = old.lines().count();
        let new_lines = new.lines().count();
        diff.push_str(&format!("@@ -1,{old_lines} +1,{new_lines} @@\n"));
        for line in old.lines() {
            diff.push_str(&format!("-{line}\n"));
        }
        for line in new.lines() {
            diff.push_str(&format!("+{line}\n"));
        }
    }
    if diff.is_empty() {
        diff = input_str(input, "new_source").to_string();
    }
    diff
}

fn mcp_item(call: &ToolCall, progress: Progress<'_>) -> ThreadItemPayload {
    let mut parts = call.name.trim_start_matches("mcp__").splitn(2, "__");
    let server = parts.next().unwrap_or_default().to_string();
    let tool = parts.next().unwrap_or_default().to_string();
    let (status, result) = match progress {
        Progress::Running => (McpToolCallStatus::InProgress, None),
        Progress::Finished(outcome) => {
            let content = match outcome.content {
                Value::Array(blocks) => blocks.clone(),
                Value::Null => Vec::new(),
                other => vec![serde_json::json!({"type": "text", "text": result_text(other)})],
            };
            let status = if outcome.is_error {
                McpToolCallStatus::Failed
            } else {
                McpToolCallStatus::Completed
            };
            let result = McpToolCallResult {
                content,
                structured_content: None,
                meta: None,
            };
            (status, Some(Box::new(result)))
        }
    };
    ThreadItemPayload::McpToolCall {
        id: call.id.clone(),
        server,
        tool,
        status,
        arguments: call.input.clone(),
        app_context: None,
        mcp_app_resource_uri: None,
        mcp_app_ui: None,
        plugin_id: None,
        read_only_hint: None,
        result,
        error: None,
        duration_ms: None,
    }
}

fn web_search_item(call: &ToolCall) -> ThreadItemPayload {
    let query = input_str(&call.input, "query").to_string();
    ThreadItemPayload::WebSearch(WebSearchItem {
        id: call.id.clone(),
        query: query.clone(),
        action: Some(WebSearchAction::Search {
            query: Some(query),
            queries: None,
        }),
        results: None,
    })
}

fn dynamic_item(call: &ToolCall, progress: Progress<'_>) -> ThreadItemPayload {
    let (status, content_items, success) = match progress {
        Progress::Running => (DynamicToolCallStatus::InProgress, None, None),
        Progress::Finished(outcome) => {
            let status = if outcome.is_error {
                DynamicToolCallStatus::Failed
            } else {
                DynamicToolCallStatus::Completed
            };
            let text = result_text(outcome.content);
            (
                status,
                Some(vec![DynamicToolCallOutputContentItem::InputText { text }]),
                Some(!outcome.is_error),
            )
        }
    };
    ThreadItemPayload::DynamicToolCall {
        id: call.id.clone(),
        namespace: None,
        tool: call.name.clone(),
        arguments: call.input.clone(),
        status,
        content_items,
        success,
        duration_ms: None,
    }
}

#[cfg(test)]
#[path = "items_tests.rs"]
mod tests;
