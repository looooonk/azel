//! Presents Antigravity's permission requests as Codex approval requests and
//! turns the user's answers back into the permission options Antigravity
//! offered.

use crate::items::changes_files;
use azel_antigravity::RpcRequestId;
use azel_antigravity::protocol::PermissionOption;
use azel_antigravity::protocol::PermissionOutcome;
use azel_antigravity::protocol::RequestPermission;
use azel_antigravity::protocol::ToolKind;
use codex_app_server_protocol::CommandExecutionApprovalDecision;
use codex_app_server_protocol::CommandExecutionApprovalKind;
use codex_app_server_protocol::CommandExecutionRequestApprovalParams;
use codex_app_server_protocol::CommandExecutionRequestApprovalResponse;
use codex_app_server_protocol::FileChangeApprovalDecision;
use codex_app_server_protocol::FileChangeRequestApprovalParams;
use codex_app_server_protocol::FileChangeRequestApprovalResponse;
use codex_app_server_protocol::RequestId;
use codex_app_server_protocol::ServerRequest;
use codex_utils_absolute_path::AbsolutePathBuf;
use serde_json::Value;

/// Prefix of the request IDs Azel gives Antigravity's permission requests.
pub const ANTIGRAVITY_REQUEST_PREFIX: &str = "antigravity-request-";

/// Prefix of the `approval_id` on approvals for tools other than shell
/// commands, followed by the tool's name, so an interface can title them.
pub const TOOL_APPROVAL_PREFIX: &str = "antigravity-tool:";

/// Whether a request ID belongs to an Antigravity permission request.
pub fn is_antigravity_request(request_id: &RequestId) -> bool {
    matches!(request_id, RequestId::String(id) if id.starts_with(ANTIGRAVITY_REQUEST_PREFIX))
}

/// How a request was presented, which decides how its answer is read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum PromptKind {
    Command,
    FileChange,
}

/// A permission request waiting for the user.
#[derive(Debug, Clone)]
pub(crate) struct Prompt {
    pub(crate) thread_id: String,
    /// The ID of Antigravity's request, which the answer goes to.
    pub(crate) acp_request_id: RpcRequestId,
    pub(crate) tool_call_id: String,
    pub(crate) review: Option<(String, Value)>,
    pub(crate) kind: PromptKind,
    pub(crate) options: Vec<PermissionOption>,
}

/// Require both one-time choices. A delegated review must never fall back
/// to a persistent rule when ACP only offers an "always" option.
pub(crate) fn reviewable_tool(request: &RequestPermission) -> Option<(String, Value)> {
    option(&request.options, "allow_once")?;
    option(&request.options, "reject_once")?;
    let call = &request.tool_call;
    Some((call.name.clone()?, call.raw_input.clone()?))
}

/// What the session should do with the user's answer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Answer {
    pub(crate) outcome: PermissionOutcome,
    pub(crate) declined: bool,
    /// The user also asked to stop the turn.
    pub(crate) cancel_turn: bool,
}

/// Builds the request an interface shows for a permission request.
pub(crate) fn present(
    request_id: RequestId,
    request: &RequestPermission,
    turn_id: &str,
    cwd: &AbsolutePathBuf,
    started_at_ms: i64,
) -> (ServerRequest, PromptKind) {
    let call = &request.tool_call;
    let input = call.raw_input.as_ref();
    let field = |key: &str| {
        input
            .and_then(|input| input.get(key))
            .and_then(Value::as_str)
            .map(str::to_string)
    };
    let reason = field("toolSummary");
    if changes_files(call) {
        let params = FileChangeRequestApprovalParams {
            thread_id: request.session_id.clone(),
            turn_id: turn_id.to_string(),
            item_id: call.tool_call_id.clone(),
            started_at_ms,
            reason,
            grant_root: None,
        };
        let request = ServerRequest::FileChangeRequestApproval { request_id, params };
        return (request, PromptKind::FileChange);
    }
    let (command, approval_id) = if call.kind() == ToolKind::Execute {
        let command = field("CommandLine")
            .or_else(|| call.title.clone())
            .unwrap_or_default();
        (command, None)
    } else {
        let name = call
            .name
            .clone()
            .or_else(|| call.kind.clone())
            .unwrap_or_else(|| "tool".to_string());
        let summary = call.title.clone().unwrap_or_default();
        (summary, Some(format!("{TOOL_APPROVAL_PREFIX}{name}")))
    };
    let mut decisions = vec![CommandExecutionApprovalDecision::Accept];
    if option(&request.options, "allow_always").is_some() {
        decisions.push(CommandExecutionApprovalDecision::AcceptForSession);
    }
    decisions.extend([
        CommandExecutionApprovalDecision::Decline,
        CommandExecutionApprovalDecision::Cancel,
    ]);
    let params = CommandExecutionRequestApprovalParams {
        kind: CommandExecutionApprovalKind::Command,
        thread_id: request.session_id.clone(),
        turn_id: turn_id.to_string(),
        item_id: call.tool_call_id.clone(),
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

/// Reads the user's answer to a permission request.
///
/// # Errors
///
/// Fails when the answer does not match the request it answers.
pub(crate) fn answer(prompt: &Prompt, result: Value) -> Result<Answer, serde_json::Error> {
    let choice = match prompt.kind {
        PromptKind::Command => {
            let response: CommandExecutionRequestApprovalResponse = serde_json::from_value(result)?;
            match response.decision {
                CommandExecutionApprovalDecision::Accept => Choice::AllowOnce,
                CommandExecutionApprovalDecision::AcceptForSession
                | CommandExecutionApprovalDecision::AcceptWithExecpolicyAmendment { .. }
                | CommandExecutionApprovalDecision::ApplyNetworkPolicyAmendment { .. } => {
                    Choice::AllowAlways
                }
                CommandExecutionApprovalDecision::Decline => Choice::Reject,
                CommandExecutionApprovalDecision::Cancel => Choice::Cancel,
            }
        }
        PromptKind::FileChange => {
            let response: FileChangeRequestApprovalResponse = serde_json::from_value(result)?;
            match response.decision {
                FileChangeApprovalDecision::Accept => Choice::AllowOnce,
                FileChangeApprovalDecision::AcceptForSession => Choice::AllowAlways,
                FileChangeApprovalDecision::Decline => Choice::Reject,
                FileChangeApprovalDecision::Cancel => Choice::Cancel,
            }
        }
    };
    Ok(choose(&prompt.options, choice))
}

/// The answer that rejects a request, for a user who dismissed it.
pub(crate) fn rejection(prompt: &Prompt) -> Answer {
    choose(&prompt.options, Choice::Reject)
}

#[derive(Clone, Copy)]
enum Choice {
    AllowOnce,
    AllowAlways,
    Reject,
    Cancel,
}

fn choose(options: &[PermissionOption], choice: Choice) -> Answer {
    let selected = |kinds: &[&str]| {
        kinds
            .iter()
            .find_map(|kind| option(options, kind))
            .map_or(PermissionOutcome::Cancelled, |option| {
                PermissionOutcome::Selected(option.option_id.clone())
            })
    };
    match choice {
        Choice::AllowOnce => Answer {
            outcome: selected(&["allow_once", "allow_always"]),
            declined: false,
            cancel_turn: false,
        },
        Choice::AllowAlways => Answer {
            outcome: selected(&["allow_always", "allow_once"]),
            declined: false,
            cancel_turn: false,
        },
        Choice::Reject => Answer {
            outcome: selected(&["reject_once", "reject_always"]),
            declined: true,
            cancel_turn: false,
        },
        Choice::Cancel => Answer {
            outcome: selected(&["reject_once", "reject_always"]),
            declined: true,
            cancel_turn: true,
        },
    }
}

fn option<'a>(options: &'a [PermissionOption], kind: &str) -> Option<&'a PermissionOption> {
    options.iter().find(|option| option.kind == kind)
}

#[cfg(test)]
#[path = "approvals_tests.rs"]
mod tests;
