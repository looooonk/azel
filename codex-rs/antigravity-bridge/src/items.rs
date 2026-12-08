//! Maps Antigravity tool calls onto Codex thread items, so every harness
//! renders with the same cards: commands, reads and searches, file changes,
//! page fetches, and generic tools.

use azel_antigravity::protocol::ContentBlock;
use azel_antigravity::protocol::ToolCall;
use azel_antigravity::protocol::ToolCallContent;
use azel_antigravity::protocol::ToolCallStatus;
use azel_antigravity::protocol::ToolKind;
use codex_app_server_protocol::CommandAction;
use codex_app_server_protocol::CommandExecutionSource;
use codex_app_server_protocol::CommandExecutionStatus;
use codex_app_server_protocol::DynamicToolCallOutputContentItem;
use codex_app_server_protocol::DynamicToolCallStatus;
use codex_app_server_protocol::FileUpdateChange;
use codex_app_server_protocol::PatchApplyStatus;
use codex_app_server_protocol::PatchChangeKind;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::WebSearchAction;
use codex_app_server_protocol::WebSearchItem;
use codex_utils_absolute_path::AbsolutePathBuf;
use serde_json::Value;

/// How a tool call ended, when it has.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Outcome {
    Running,
    Completed,
    Failed,
    /// The user denied the tool's permission request.
    Declined,
}

impl Outcome {
    pub(crate) fn of(call: &ToolCall, declined: bool) -> Self {
        match call.status() {
            ToolCallStatus::Pending | ToolCallStatus::InProgress => Self::Running,
            ToolCallStatus::Completed => Self::Completed,
            ToolCallStatus::Failed if declined => Self::Declined,
            ToolCallStatus::Failed => Self::Failed,
        }
    }
}

/// Whether a call changes files, so its card should show a diff.
pub(crate) fn changes_files(call: &ToolCall) -> bool {
    matches!(
        call.kind(),
        ToolKind::Edit | ToolKind::Delete | ToolKind::Move
    )
}

/// Whether a file-changing call carries its diff yet. Its card waits for
/// the diff so it is not shown empty first.
pub(crate) fn has_diff(call: &ToolCall) -> bool {
    call.content
        .iter()
        .flatten()
        .any(|content| matches!(content, ToolCallContent::Diff { .. }))
}

/// Applies a later report of a tool call to what is known of it.
///
/// ACP replaces a call's content with each update's, so a denied or failed
/// edit would lose the diff it proposed to its error text. The diff is kept
/// so the card still shows what was refused, as a declined Codex patch does.
pub(crate) fn merge_call(call: &mut ToolCall, update: ToolCall) {
    let replaces_diff = update.content.is_some() && !has_diff(&update);
    let proposed: Vec<ToolCallContent> = if replaces_diff {
        call.content
            .iter()
            .flatten()
            .filter(|content| matches!(content, ToolCallContent::Diff { .. }))
            .cloned()
            .collect()
    } else {
        Vec::new()
    };
    call.merge(update);
    if !proposed.is_empty() {
        call.content.get_or_insert_with(Vec::new).extend(proposed);
    }
}

/// Builds the thread item that represents a tool call.
pub(crate) fn tool_item(
    call: &ToolCall,
    cwd: &AbsolutePathBuf,
    outcome: Outcome,
) -> ThreadItemPayload {
    match call.kind() {
        ToolKind::Execute => command_item(call, cwd, outcome, command_line(call), Vec::new()),
        ToolKind::Read => read_item(call, cwd, outcome),
        ToolKind::Search => search_item(call, cwd, outcome),
        ToolKind::Edit | ToolKind::Delete | ToolKind::Move => file_item(call, outcome),
        ToolKind::Fetch => fetch_item(call),
        ToolKind::Think | ToolKind::Other => dynamic_item(call, outcome),
    }
}

/// The text a tool call produced.
pub(crate) fn output_text(call: &ToolCall) -> String {
    let content: Vec<&str> = call
        .content
        .iter()
        .flatten()
        .filter_map(|content| match content {
            ToolCallContent::Content { content } => content.text(),
            ToolCallContent::Diff { .. } | ToolCallContent::Other => None,
        })
        .collect();
    if !content.is_empty() {
        return content.join("\n");
    }
    match &call.raw_output {
        Some(Value::String(text)) => text.clone(),
        Some(Value::Null) | None => String::new(),
        Some(Value::Object(fields)) if fields.is_empty() => String::new(),
        Some(other) => other.to_string(),
    }
}

/// The most telling string field of a tool's input, by any of `keys`.
fn input_field(call: &ToolCall, keys: &[&str]) -> Option<String> {
    let input = call.raw_input.as_ref()?;
    keys.iter()
        .find_map(|key| input.get(*key).and_then(Value::as_str))
        .map(str::to_string)
}

fn title(call: &ToolCall) -> String {
    call.title
        .clone()
        .or_else(|| call.name.clone())
        .unwrap_or_else(|| "tool".to_string())
}

fn command_line(call: &ToolCall) -> String {
    input_field(call, &["CommandLine", "commandLine", "command", "cmd"])
        .unwrap_or_else(|| title(call))
}

/// The path a tool works on: its first location, or a path in its input.
fn target_path(call: &ToolCall) -> Option<String> {
    call.locations
        .iter()
        .flatten()
        .map(|location| location.path.clone())
        .next()
        .or_else(|| {
            input_field(
                call,
                &["Path", "path", "AbsolutePath", "file_path", "FilePath"],
            )
        })
}

fn relative_to(path: &str, cwd: &AbsolutePathBuf) -> String {
    std::path::Path::new(path)
        .strip_prefix(cwd.as_path())
        .map(|relative| relative.to_string_lossy().into_owned())
        .ok()
        .filter(|relative| !relative.is_empty())
        .unwrap_or_else(|| path.to_string())
}

fn command_item(
    call: &ToolCall,
    cwd: &AbsolutePathBuf,
    outcome: Outcome,
    command: String,
    command_actions: Vec<CommandAction>,
) -> ThreadItemPayload {
    let (status, exit_code) = match outcome {
        Outcome::Running => (CommandExecutionStatus::InProgress, None),
        Outcome::Completed => (CommandExecutionStatus::Completed, Some(0)),
        Outcome::Failed => (CommandExecutionStatus::Failed, Some(1)),
        Outcome::Declined => (CommandExecutionStatus::Declined, None),
    };
    let aggregated_output = (outcome != Outcome::Running).then(|| output_text(call));
    ThreadItemPayload::CommandExecution {
        sandbox_type: None,
        model_context: None,
        id: call.tool_call_id.clone(),
        plugin_id: None,
        script_path: None,
        command,
        cwd: cwd.clone().into(),
        process_id: None,
        source: CommandExecutionSource::Agent,
        status,
        command_actions,
        aggregated_output,
        exit_code,
        duration_ms: None,
    }
}

fn read_item(call: &ToolCall, cwd: &AbsolutePathBuf, outcome: Outcome) -> ThreadItemPayload {
    let path = target_path(call).unwrap_or_default();
    let shown = relative_to(&path, cwd);
    let name = std::path::Path::new(&path)
        .file_name()
        .map_or_else(|| path.clone(), |name| name.to_string_lossy().into_owned());
    let command = format!("Read({shown})");
    let action = CommandAction::Read {
        command: command.clone(),
        name,
        path: AbsolutePathBuf::resolve_path_against_base(&path, cwd.as_path()).into(),
    };
    command_item(call, cwd, outcome, command, vec![action])
}

fn search_item(call: &ToolCall, cwd: &AbsolutePathBuf, outcome: Outcome) -> ThreadItemPayload {
    let query = input_field(
        call,
        &["Query", "query", "Pattern", "pattern", "SearchPath"],
    );
    let path = target_path(call).map(|path| relative_to(&path, cwd));
    let command = format!("Search({})", query.as_deref().unwrap_or(&title(call)));
    let action = CommandAction::Search {
        command: command.clone(),
        query,
        path,
    };
    command_item(call, cwd, outcome, command, vec![action])
}

fn file_item(call: &ToolCall, outcome: Outcome) -> ThreadItemPayload {
    let mut changes: Vec<FileUpdateChange> = call
        .content
        .iter()
        .flatten()
        .filter_map(|content| match content {
            ToolCallContent::Diff {
                path,
                old_text,
                new_text,
            } => Some(file_change(call, path, old_text.as_deref(), new_text)),
            ToolCallContent::Content { .. } | ToolCallContent::Other => None,
        })
        .collect();
    if changes.is_empty()
        && let Some(path) = target_path(call)
    {
        changes.push(FileUpdateChange {
            kind: if call.kind() == ToolKind::Delete {
                PatchChangeKind::Delete
            } else {
                PatchChangeKind::Update { move_path: None }
            },
            path,
            diff: String::new(),
        });
    }
    let status = match outcome {
        Outcome::Running => PatchApplyStatus::InProgress,
        Outcome::Completed => PatchApplyStatus::Completed,
        Outcome::Failed => PatchApplyStatus::Failed,
        Outcome::Declined => PatchApplyStatus::Declined,
    };
    ThreadItemPayload::FileChange {
        id: call.tool_call_id.clone(),
        changes,
        status,
    }
}

fn file_change(call: &ToolCall, path: &str, old: Option<&str>, new: &str) -> FileUpdateChange {
    let (kind, diff) = match old {
        None => (PatchChangeKind::Add, new.to_string()),
        Some(old) if call.kind() == ToolKind::Delete && new.is_empty() => {
            (PatchChangeKind::Delete, old.to_string())
        }
        Some(old) => (
            PatchChangeKind::Update { move_path: None },
            similar::TextDiff::from_lines(old, new)
                .unified_diff()
                .context_radius(3)
                .to_string(),
        ),
    };
    FileUpdateChange {
        path: path.to_string(),
        kind,
        diff,
    }
}

fn fetch_item(call: &ToolCall) -> ThreadItemPayload {
    let url = input_field(call, &["Url", "url", "URL"]);
    let query = input_field(call, &["Query", "query"]);
    let action = match (&url, &query) {
        (Some(url), _) => WebSearchAction::OpenPage {
            url: Some(url.clone()),
        },
        (None, query) => WebSearchAction::Search {
            query: query.clone(),
            queries: None,
        },
    };
    ThreadItemPayload::WebSearch(WebSearchItem {
        id: call.tool_call_id.clone(),
        query: query.or(url).unwrap_or_else(|| title(call)),
        action: Some(action),
        results: None,
    })
}

fn dynamic_item(call: &ToolCall, outcome: Outcome) -> ThreadItemPayload {
    let (status, success) = match outcome {
        Outcome::Running => (DynamicToolCallStatus::InProgress, None),
        Outcome::Completed => (DynamicToolCallStatus::Completed, Some(true)),
        Outcome::Failed | Outcome::Declined => (DynamicToolCallStatus::Failed, Some(false)),
    };
    let content_items = (outcome != Outcome::Running).then(|| {
        vec![DynamicToolCallOutputContentItem::InputText {
            text: output_text(call),
        }]
    });
    ThreadItemPayload::DynamicToolCall {
        id: call.tool_call_id.clone(),
        namespace: None,
        tool: call.name.clone().unwrap_or_else(|| title(call)),
        arguments: call.raw_input.clone().unwrap_or(Value::Null),
        status,
        content_items,
        success,
        duration_ms: None,
    }
}

/// Text of a message chunk, or a note for content Azel cannot show.
pub(crate) fn chunk_text(content: &ContentBlock) -> String {
    match content {
        ContentBlock::Text { text } => text.clone(),
        ContentBlock::Image { .. } => "[image]".to_string(),
        ContentBlock::ResourceLink { uri, .. } => uri.clone(),
        ContentBlock::Other => String::new(),
    }
}

#[cfg(test)]
#[path = "items_tests.rs"]
mod tests;
