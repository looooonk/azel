//! Messages Azel writes to Claude Code's stdin.

use super::control::PermissionMode;
use serde::Serialize;
use serde_json::Value;

/// One line of stream-json input.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum InputMessage {
    /// A user turn. Sent while a turn runs, it is queued for the model.
    User {
        message: UserTurn,
        parent_tool_use_id: Option<String>,
        /// Claude Code fills in the running session; the host sends it empty.
        session_id: String,
        /// The transcript record ID for the prompt; Claude Code picks one when unset.
        #[serde(skip_serializing_if = "Option::is_none")]
        uuid: Option<String>,
    },
    /// A request for Claude Code to act on.
    ControlRequest {
        request_id: String,
        request: ClaudeRequest,
    },
    /// The host's answer to a request Claude Code sent.
    ControlResponse { response: HostResponse },
}

impl InputMessage {
    /// A plain-text user turn.
    pub fn user_text(text: impl Into<String>) -> Self {
        Self::user_turn(UserTurnContent::Text(text.into()))
    }

    /// A user turn made of content blocks, for example text with images.
    pub fn user_blocks(blocks: Vec<InputContent>) -> Self {
        Self::user_turn(UserTurnContent::Blocks(blocks))
    }

    fn user_turn(content: UserTurnContent) -> Self {
        Self::User {
            message: UserTurn {
                role: "user",
                content,
            },
            parent_tool_use_id: None,
            session_id: String::new(),
            uuid: None,
        }
    }

    /// Names the transcript record a user turn creates, so the turn can be
    /// found again later, for example to fork before it.
    pub fn with_uuid(mut self, record_uuid: impl Into<String>) -> Self {
        if let Self::User { uuid, .. } = &mut self {
            *uuid = Some(record_uuid.into());
        }
        self
    }

    /// Serializes the message as one line of stream-json, without the newline.
    ///
    /// # Errors
    ///
    /// Fails only if an embedded JSON value cannot be serialized.
    pub fn to_line(&self) -> Result<String, serde_json::Error> {
        serde_json::to_string(self)
    }
}

/// The message body of a user turn.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct UserTurn {
    role: &'static str,
    content: UserTurnContent,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(untagged)]
enum UserTurnContent {
    Text(String),
    Blocks(Vec<InputContent>),
}

/// Content the user contributes to a turn.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum InputContent {
    Text { text: String },
    Image { source: ImageSource },
}

/// Image data sent inline with a user turn.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ImageSource {
    Base64 { media_type: String, data: String },
}

/// Requests the host sends to Claude Code.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "subtype", rename_all = "snake_case")]
pub enum ClaudeRequest {
    /// The handshake that returns models, commands, and session settings.
    Initialize {},
    /// Stop the running turn.
    Interrupt {},
    /// Switch models; `None` returns to the session's default model.
    SetModel {
        model: Option<String>,
    },
    SetPermissionMode {
        mode: PermissionMode,
    },
    /// Merges settings such as `effortLevel` into the session's flag settings.
    ApplyFlagSettings {
        settings: Value,
    },
    /// Reads subscription limits and the session's cost.
    GetUsage {
        /// Skips the local transcript scan that only the usage report needs.
        skip_behaviors: bool,
    },
    /// Reads how the context window is being used.
    GetContextUsage {
        /// `summary` answers from local estimates; `full` counts each category.
        detail: String,
    },
    /// Lists MCP servers and their connection state.
    McpStatus {},
    /// Reads the effective settings, including enabled plugins.
    GetSettings {},
    /// Enables or disables an MCP server.
    McpToggle {
        #[serde(rename = "serverName")]
        server_name: String,
        enabled: bool,
    },
    /// Sets the session's title.
    RenameSession {
        title: String,
    },
    /// Stops a background task, such as a shell command or monitor.
    StopTask {
        task_id: String,
    },
}

impl ClaudeRequest {
    /// The request's wire subtype, for diagnostics.
    pub fn subtype(&self) -> &'static str {
        match self {
            Self::Initialize {} => "initialize",
            Self::Interrupt {} => "interrupt",
            Self::SetModel { .. } => "set_model",
            Self::SetPermissionMode { .. } => "set_permission_mode",
            Self::ApplyFlagSettings { .. } => "apply_flag_settings",
            Self::GetUsage { .. } => "get_usage",
            Self::GetContextUsage { .. } => "get_context_usage",
            Self::McpStatus {} => "mcp_status",
            Self::GetSettings {} => "get_settings",
            Self::McpToggle { .. } => "mcp_toggle",
            Self::RenameSession { .. } => "rename_session",
            Self::StopTask { .. } => "stop_task",
        }
    }
}

/// The host's answer to a control request from Claude Code.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "subtype", rename_all = "snake_case")]
pub enum HostResponse {
    Success {
        request_id: String,
        response: PermissionDecision,
    },
    Error {
        request_id: String,
        error: String,
    },
}

/// The host's decision on a tool call.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "behavior", rename_all = "snake_case")]
pub enum PermissionDecision {
    Allow {
        /// The input the tool runs with; usually the requested input unchanged.
        #[serde(rename = "updatedInput")]
        updated_input: Value,
        /// Permission suggestions the user accepted, such as "always allow".
        #[serde(rename = "updatedPermissions", skip_serializing_if = "Vec::is_empty")]
        updated_permissions: Vec<Value>,
    },
    Deny {
        /// Shown to the model as the reason for the denial.
        message: String,
        /// Whether to stop the turn instead of letting the model continue.
        interrupt: bool,
    },
}
