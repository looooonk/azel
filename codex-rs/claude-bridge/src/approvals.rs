//! Presents Claude Code's permission prompts as Codex approval requests and
//! turns the user's answers back into Claude Code permission decisions.

use crate::items::is_file_tool;
use azel_claude_code::protocol::PermissionDecision;
use azel_claude_code::protocol::PermissionRequest;
use codex_app_server_protocol::CommandExecutionApprovalDecision;
use codex_app_server_protocol::CommandExecutionApprovalKind;
use codex_app_server_protocol::CommandExecutionRequestApprovalParams;
use codex_app_server_protocol::CommandExecutionRequestApprovalResponse;
use codex_app_server_protocol::FileChangeApprovalDecision;
use codex_app_server_protocol::FileChangeRequestApprovalParams;
use codex_app_server_protocol::FileChangeRequestApprovalResponse;
use codex_app_server_protocol::RequestId;
use codex_app_server_protocol::ServerRequest;
use codex_app_server_protocol::ToolRequestUserInputOption;
use codex_app_server_protocol::ToolRequestUserInputParams;
use codex_app_server_protocol::ToolRequestUserInputQuestion;
use codex_app_server_protocol::ToolRequestUserInputResponse;
use codex_utils_absolute_path::AbsolutePathBuf;
use serde_json::Value;

/// Prefix of the request IDs Azel gives Claude Code prompts.
pub const CLAUDE_REQUEST_PREFIX: &str = "claude-request-";

/// Prefix of the `approval_id` on approvals for tools other than shell
/// commands, followed by the tool's name, so the TUI can title them.
pub const TOOL_APPROVAL_PREFIX: &str = "claude-tool:";

/// Prefix of the ID of an `AskUserQuestion` question that lets the user pick
/// several options, such as `claude-multi:q0`. The answer to such a question
/// lists every option picked.
pub const MULTI_SELECT_QUESTION_PREFIX: &str = "claude-multi:";

/// The plan-approval choices offered when Claude Code leaves plan mode.
const PLAN_ACCEPT_EDITS: &str = "Yes, and auto-accept edits";
const PLAN_MANUAL: &str = "Yes, and manually approve edits";
const PLAN_KEEP: &str = "No, keep planning";
const PLAN_QUESTION_ID: &str = "plan";

/// Whether a request ID belongs to a Claude Code prompt.
pub fn is_claude_request(request_id: &RequestId) -> bool {
    matches!(request_id, RequestId::String(id) if id.starts_with(CLAUDE_REQUEST_PREFIX))
}

/// How a prompt was presented, which decides how its answer is read.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum PromptKind {
    Command,
    FileChange,
    /// `AskUserQuestion`, with the text of each question by its ID.
    Questions(Vec<(String, String)>),
    /// `ExitPlanMode`.
    PlanExit,
}

/// A Claude Code prompt waiting for the user.
#[derive(Debug, Clone)]
pub(crate) struct Prompt {
    pub(crate) claude_request_id: String,
    pub(crate) tool_name: String,
    pub(crate) kind: PromptKind,
    pub(crate) input: Value,
    pub(crate) suggestions: Vec<Value>,
}

/// What the session should do once a prompt is answered.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Answer {
    pub(crate) decision: PermissionDecision,
    /// Plan approval also switches the permission mode.
    pub(crate) permission_mode: Option<azel_claude_code::protocol::PermissionMode>,
}

/// Builds the request the TUI shows for a `can_use_tool` prompt.
pub(crate) fn present(
    request_id: RequestId,
    request: &PermissionRequest,
    thread_id: &str,
    turn_id: &str,
    cwd: &AbsolutePathBuf,
    started_at_ms: i64,
) -> (ServerRequest, PromptKind) {
    // Even in bypassPermissions Claude may require a decision. The model's
    // description explains the intent, while Claude's reason explains the stop.
    let reason = match (&request.description, &request.decision_reason) {
        (Some(description), Some(reason)) if description != reason => {
            Some(format!("{description}\n\n{reason}"))
        }
        _ => request
            .description
            .clone()
            .or_else(|| request.decision_reason.clone()),
    };
    let tool = request.tool_name.as_str();
    if tool == "AskUserQuestion" {
        let mut ids = Vec::new();
        let questions = request
            .input
            .get("questions")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .enumerate()
            .map(|(index, question)| {
                let text = string(question, "question");
                let multi_select = question.get("multiSelect").and_then(Value::as_bool);
                let id = if multi_select == Some(true) {
                    format!("{MULTI_SELECT_QUESTION_PREFIX}q{index}")
                } else {
                    format!("q{index}")
                };
                ids.push((id.clone(), text.clone()));
                let options = question
                    .get("options")
                    .and_then(Value::as_array)
                    .map(|options| {
                        options
                            .iter()
                            .map(|option| ToolRequestUserInputOption {
                                label: string(option, "label"),
                                description: string(option, "description"),
                            })
                            .collect()
                    });
                ToolRequestUserInputQuestion {
                    id,
                    header: string(question, "header"),
                    question: text,
                    is_other: true,
                    is_secret: false,
                    options,
                }
            })
            .collect();
        let params = ToolRequestUserInputParams {
            thread_id: thread_id.to_string(),
            turn_id: turn_id.to_string(),
            item_id: request.tool_use_id.clone(),
            questions,
            is_blocking: true,
            auto_resolution_ms: None,
        };
        let request = ServerRequest::ToolRequestUserInput { request_id, params };
        return (request, PromptKind::Questions(ids));
    }
    if tool == "ExitPlanMode" {
        let options = [PLAN_ACCEPT_EDITS, PLAN_MANUAL, PLAN_KEEP]
            .into_iter()
            .map(|label| ToolRequestUserInputOption {
                label: label.to_string(),
                description: String::new(),
            })
            .collect();
        let params = ToolRequestUserInputParams {
            thread_id: thread_id.to_string(),
            turn_id: turn_id.to_string(),
            item_id: request.tool_use_id.clone(),
            questions: vec![ToolRequestUserInputQuestion {
                id: PLAN_QUESTION_ID.to_string(),
                header: "Plan".to_string(),
                question: "Would you like to proceed with this plan?".to_string(),
                is_other: true,
                is_secret: false,
                options: Some(options),
            }],
            is_blocking: true,
            auto_resolution_ms: None,
        };
        let request = ServerRequest::ToolRequestUserInput { request_id, params };
        return (request, PromptKind::PlanExit);
    }
    if is_file_tool(tool) {
        let params = FileChangeRequestApprovalParams {
            thread_id: thread_id.to_string(),
            turn_id: turn_id.to_string(),
            item_id: request.tool_use_id.clone(),
            started_at_ms,
            reason,
            grant_root: None,
        };
        let request = ServerRequest::FileChangeRequestApproval { request_id, params };
        return (request, PromptKind::FileChange);
    }
    let (command, approval_id) = if tool == "Bash" {
        (string(&request.input, "command"), None)
    } else {
        let name = request
            .display_name
            .clone()
            .unwrap_or_else(|| tool.to_string());
        (
            tool_summary(&request.input),
            Some(format!("{TOOL_APPROVAL_PREFIX}{name}")),
        )
    };
    let mut decisions = vec![CommandExecutionApprovalDecision::Accept];
    if !request.permission_suggestions.is_empty() {
        decisions.push(CommandExecutionApprovalDecision::AcceptForSession);
    }
    decisions.extend([
        CommandExecutionApprovalDecision::Decline,
        CommandExecutionApprovalDecision::Cancel,
    ]);
    let params = CommandExecutionRequestApprovalParams {
        kind: CommandExecutionApprovalKind::Command,
        thread_id: thread_id.to_string(),
        turn_id: turn_id.to_string(),
        item_id: request.tool_use_id.clone(),
        started_at_ms,
        approval_id,
        environment_id: None,
        reason,
        network_approval_context: None,
        command: Some(command),
        cwd: Some(cwd.clone().into()),
        command_actions: None,
        additional_permissions: None,
        proposed_execpolicy_amendment: None,
        proposed_network_policy_amendments: None,
        available_decisions: Some(decisions),
    };
    let request = ServerRequest::CommandExecutionRequestApproval { request_id, params };
    (request, PromptKind::Command)
}

/// Reads the TUI's answer to a prompt.
///
/// # Errors
///
/// Fails when the answer does not match the prompt it answers.
pub(crate) fn answer(prompt: &Prompt, result: Value) -> Result<Answer, serde_json::Error> {
    let allow = |input: Value, permissions: Vec<Value>| PermissionDecision::Allow {
        updated_input: input,
        updated_permissions: permissions,
    };
    let deny = |message: &str, interrupt: bool| PermissionDecision::Deny {
        message: message.to_string(),
        interrupt,
    };
    let decision = match &prompt.kind {
        PromptKind::Command => {
            let response: CommandExecutionRequestApprovalResponse = serde_json::from_value(result)?;
            match response.decision {
                CommandExecutionApprovalDecision::Accept => allow(prompt.input.clone(), Vec::new()),
                CommandExecutionApprovalDecision::AcceptForSession
                | CommandExecutionApprovalDecision::AcceptWithExecpolicyAmendment { .. }
                | CommandExecutionApprovalDecision::ApplyNetworkPolicyAmendment { .. } => {
                    allow(prompt.input.clone(), prompt.suggestions.clone())
                }
                CommandExecutionApprovalDecision::Decline => {
                    deny(DECLINED, /*interrupt*/ false)
                }
                CommandExecutionApprovalDecision::Cancel => deny(DECLINED, /*interrupt*/ true),
            }
        }
        PromptKind::FileChange => {
            let response: FileChangeRequestApprovalResponse = serde_json::from_value(result)?;
            match response.decision {
                FileChangeApprovalDecision::Accept => allow(prompt.input.clone(), Vec::new()),
                FileChangeApprovalDecision::AcceptForSession => {
                    allow(prompt.input.clone(), prompt.suggestions.clone())
                }
                FileChangeApprovalDecision::Decline => deny(DECLINED, /*interrupt*/ false),
                FileChangeApprovalDecision::Cancel => deny(DECLINED, /*interrupt*/ true),
            }
        }
        PromptKind::Questions(questions) => {
            let response: ToolRequestUserInputResponse = serde_json::from_value(result)?;
            let mut answers = serde_json::Map::new();
            for (id, question) in questions {
                if let Some(answer) = response.answers.get(id)
                    && !answer.answers.is_empty()
                {
                    answers.insert(question.clone(), Value::String(answer.answers.join(", ")));
                }
            }
            if answers.is_empty() {
                deny(
                    "The user dismissed the question without answering.",
                    /*interrupt*/ false,
                )
            } else {
                let mut input = prompt.input.clone();
                if let Value::Object(fields) = &mut input {
                    fields.insert("answers".to_string(), Value::Object(answers));
                }
                allow(input, Vec::new())
            }
        }
        PromptKind::PlanExit => {
            let response: ToolRequestUserInputResponse = serde_json::from_value(result)?;
            let choice = response
                .answers
                .get(PLAN_QUESTION_ID)
                .and_then(|answer| answer.answers.first())
                .cloned()
                .unwrap_or_default();
            let mode = match choice.as_str() {
                PLAN_ACCEPT_EDITS => Some(azel_claude_code::protocol::PermissionMode::AcceptEdits),
                PLAN_MANUAL => Some(azel_claude_code::protocol::PermissionMode::Default),
                _ => None,
            };
            let decision = match (&mode, choice.as_str()) {
                (Some(_), _) => allow(prompt.input.clone(), Vec::new()),
                (None, PLAN_KEEP | "") => {
                    deny("The user wants to keep planning.", /*interrupt*/ false)
                }
                (None, feedback) => deny(
                    &format!("The user wants to keep planning. Their feedback: {feedback}"),
                    /*interrupt*/ false,
                ),
            };
            return Ok(Answer {
                decision,
                permission_mode: mode,
            });
        }
    };
    Ok(Answer {
        decision,
        permission_mode: None,
    })
}

const DECLINED: &str = "The user declined this tool call.";

fn string(value: &Value, key: &str) -> String {
    value
        .get(key)
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string()
}

/// A one-line summary of a tool's input: its most telling field, or the JSON.
fn tool_summary(input: &Value) -> String {
    const KEYS: [&str; 7] = [
        "url",
        "query",
        "pattern",
        "path",
        "file_path",
        "prompt",
        "description",
    ];
    KEYS.iter()
        .find_map(|key| input.get(*key).and_then(Value::as_str))
        .map(str::to_string)
        .unwrap_or_else(|| input.to_string())
}

#[cfg(test)]
#[path = "approvals_tests.rs"]
mod tests;
