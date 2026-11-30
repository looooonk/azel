//! Control requests and responses exchanged with Claude Code.

use serde::Deserialize;
use serde::Deserializer;
use serde::Serialize;
use serde::Serializer;
use serde_json::Value;

/// A control request Claude Code sends to the host.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct InboundControlRequest {
    pub request_id: String,
    pub request: HostRequest,
}

/// What Claude Code is asking the host to do.
#[derive(Debug, Clone, PartialEq)]
pub enum HostRequest {
    /// Approve or deny a tool call. Sent only when the session runs with
    /// `--permission-prompt-tool stdio`.
    CanUseTool(PermissionRequest),
    /// A request Azel does not handle; it must be answered with an error.
    Other { subtype: String, raw: Value },
}

impl<'de> Deserialize<'de> for HostRequest {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = Value::deserialize(deserializer)?;
        let subtype = raw
            .get("subtype")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        if subtype == "can_use_tool" {
            PermissionRequest::deserialize(&raw)
                .map(Self::CanUseTool)
                .map_err(serde::de::Error::custom)
        } else {
            Ok(Self::Other { subtype, raw })
        }
    }
}

/// A tool call waiting for the host's approval.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct PermissionRequest {
    pub tool_name: String,
    pub tool_use_id: String,
    pub input: Value,
    #[serde(default)]
    pub display_name: Option<String>,
    /// A short summary of the call, such as the file it writes.
    #[serde(default)]
    pub description: Option<String>,
    /// Permission updates the host may offer, such as switching to `acceptEdits`.
    #[serde(default)]
    pub permission_suggestions: Vec<Value>,
    #[serde(default)]
    pub blocked_path: Option<String>,
    #[serde(default)]
    pub decision_reason: Option<String>,
}

/// Claude Code's answer to a control request the host sent.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(tag = "subtype", rename_all = "snake_case")]
pub enum ControlResponse {
    Success {
        request_id: String,
        /// The payload documented for the request's subtype; `null` when the
        /// request was merely acknowledged.
        #[serde(default)]
        response: Value,
    },
    Error {
        request_id: String,
        error: String,
    },
}

impl ControlResponse {
    /// The request this response answers.
    pub fn request_id(&self) -> &str {
        match self {
            Self::Success { request_id, .. } | Self::Error { request_id, .. } => request_id,
        }
    }
}

/// The reply to the `initialize` handshake.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct InitializeResponse {
    #[serde(default)]
    pub models: Vec<ModelInfo>,
    #[serde(default)]
    pub commands: Vec<SlashCommand>,
    #[serde(default)]
    pub agents: Vec<AgentInfo>,
    #[serde(default)]
    pub claude_code_version: Option<String>,
    #[serde(default)]
    pub current_permission_mode: Option<PermissionMode>,
    #[serde(default)]
    pub output_style: Option<String>,
    #[serde(default)]
    pub fast_mode_state: Option<String>,
    #[serde(default)]
    pub capabilities: Vec<String>,
}

/// A model the signed-in account can select.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct ModelInfo {
    /// The value to pass to `--model` or `set_model`, such as `haiku`.
    pub value: String,
    #[serde(rename = "displayName")]
    pub display_name: String,
    #[serde(default)]
    pub description: String,
    #[serde(rename = "supportsEffort", default)]
    pub supports_effort: bool,
    #[serde(rename = "supportedEffortLevels", default)]
    pub supported_effort_levels: Vec<String>,
    /// The model ID an alias such as `opus` currently selects.
    #[serde(rename = "resolvedModel", default)]
    pub resolved_model: Option<String>,
    #[serde(rename = "supportsFastMode", default)]
    pub supports_fast_mode: bool,
}

/// A slash command available in the session.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct SlashCommand {
    pub name: String,
    #[serde(default)]
    pub description: String,
    #[serde(rename = "argumentHint", default)]
    pub argument_hint: Option<String>,
    #[serde(default)]
    pub builtin: bool,
}

/// A subagent the session can delegate to.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct AgentInfo {
    pub name: String,
    #[serde(default)]
    pub description: String,
}

/// How Claude Code decides whether a tool call needs approval.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum PermissionMode {
    /// Prompt for operations that need approval.
    Default,
    /// Approve file edits automatically.
    AcceptEdits,
    /// Skip all permission checks.
    BypassPermissions,
    /// Plan without running tools that change anything.
    Plan,
    /// Deny anything not pre-approved instead of prompting.
    DontAsk,
    /// Let Claude Code's classifier approve or deny prompts.
    Auto,
    /// A mode introduced after this build of Azel.
    Other(String),
}

impl PermissionMode {
    /// The wire name used by `--permission-mode` and `set_permission_mode`.
    pub fn as_str(&self) -> &str {
        match self {
            Self::Default => "default",
            Self::AcceptEdits => "acceptEdits",
            Self::BypassPermissions => "bypassPermissions",
            Self::Plan => "plan",
            Self::DontAsk => "dontAsk",
            Self::Auto => "auto",
            Self::Other(name) => name,
        }
    }

    fn from_name(name: String) -> Self {
        match name.as_str() {
            "default" => Self::Default,
            "acceptEdits" => Self::AcceptEdits,
            "bypassPermissions" => Self::BypassPermissions,
            "plan" => Self::Plan,
            "dontAsk" => Self::DontAsk,
            "auto" => Self::Auto,
            _ => Self::Other(name),
        }
    }
}

impl Serialize for PermissionMode {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self.as_str())
    }
}

impl<'de> Deserialize<'de> for PermissionMode {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        String::deserialize(deserializer).map(Self::from_name)
    }
}
