//! The Agent Client Protocol (version 1) messages Azel exchanges with
//! `agy acp`.
//!
//! Only what Azel uses is modeled. Decoding is lenient: unknown fields are
//! ignored, and an update, content block, or tool content Azel does not know
//! becomes an `Other` value instead of failing the whole message, so a newer
//! Antigravity release never ends a session.

use serde::Deserialize;
use serde::Serialize;
use serde_json::Value;

/// The ACP version Azel speaks.
pub const PROTOCOL_VERSION: u32 = 1;

/// Method names.
pub mod method {
    pub const INITIALIZE: &str = "initialize";
    pub const SESSION_NEW: &str = "session/new";
    pub const SESSION_FORK: &str = "session/fork";
    pub const SESSION_LOAD: &str = "session/load";
    pub const SESSION_RESUME: &str = "session/resume";
    pub const SESSION_LIST: &str = "session/list";
    pub const SESSION_CLOSE: &str = "session/close";
    pub const SESSION_PROMPT: &str = "session/prompt";
    pub const SESSION_CANCEL: &str = "session/cancel";
    pub const SESSION_SET_CONFIG_OPTION: &str = "session/set_config_option";
    pub const SESSION_UPDATE: &str = "session/update";
    pub const SESSION_REQUEST_PERMISSION: &str = "session/request_permission";
}

/// The ID of the config option that picks the model.
pub const MODEL_OPTION: &str = "model";
/// The ID of the config option that picks the thinking level.
pub const THOUGHT_LEVEL_OPTION: &str = "thought_level";
/// The ID of the config option that picks the permission mode.
pub const MODE_OPTION: &str = "mode";

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct InitializeRequest {
    pub protocol_version: u32,
    pub client_capabilities: ClientCapabilities,
    pub client_info: Implementation,
}

/// What the client implements. Azel answers no file-system or terminal
/// requests, so it says so explicitly.
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ClientCapabilities {
    pub fs: FileSystemCapabilities,
    pub terminal: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FileSystemCapabilities {
    pub read_text_file: bool,
    pub write_text_file: bool,
}

/// A client's or agent's name and release.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Implementation {
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default)]
    pub version: String,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InitializeResponse {
    pub protocol_version: u32,
    #[serde(default)]
    pub agent_capabilities: AgentCapabilities,
    #[serde(default)]
    pub agent_info: Option<Implementation>,
    #[serde(default)]
    pub auth_methods: Vec<AuthMethod>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentCapabilities {
    #[serde(default)]
    pub load_session: bool,
    #[serde(default)]
    pub session_capabilities: SessionCapabilities,
    #[serde(default)]
    pub prompt_capabilities: PromptCapabilities,
}

/// Optional session methods; each is offered when its key is present.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionCapabilities {
    #[serde(default)]
    pub list: Option<Value>,
    #[serde(default)]
    pub resume: Option<Value>,
    #[serde(default)]
    pub fork: Option<Value>,
    #[serde(default)]
    pub close: Option<Value>,
    #[serde(default)]
    pub additional_directories: Option<Value>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PromptCapabilities {
    #[serde(default)]
    pub image: bool,
    #[serde(default)]
    pub embedded_context: bool,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AuthMethod {
    pub id: String,
    #[serde(default)]
    pub name: String,
}

/// `session/new`, `session/load`, and `session/resume` share these fields.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionRequest {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    pub cwd: String,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub additional_directories: Vec<String>,
    pub mcp_servers: Vec<Value>,
}

/// What `session/new`, `session/load`, and `session/resume` return.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionResponse {
    #[serde(default)]
    pub session_id: Option<String>,
    #[serde(default, deserialize_with = "lenient_options")]
    pub config_options: Vec<ConfigOption>,
    /// The unstable model list: one entry per model and thinking level.
    #[serde(default)]
    pub models: Option<SessionModels>,
    #[serde(default)]
    pub modes: Option<SessionModes>,
    #[serde(default, rename = "_meta")]
    pub meta: Option<Value>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionModels {
    #[serde(default)]
    pub available_models: Vec<ModelInfo>,
    #[serde(default)]
    pub current_model_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelInfo {
    pub model_id: String,
    #[serde(default)]
    pub name: String,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionModes {
    #[serde(default)]
    pub current_mode_id: Option<String>,
}

/// A session setting the agent offers, such as the model.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConfigOption {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub category: Option<String>,
    #[serde(default)]
    pub current_value: Value,
    #[serde(default, deserialize_with = "flat_choices")]
    pub options: Vec<ConfigChoice>,
}

impl ConfigOption {
    /// The selected value of a select option.
    pub fn current(&self) -> Option<&str> {
        self.current_value.as_str()
    }
}

/// One value of a select option.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConfigChoice {
    pub value: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub description: Option<String>,
}

/// Finds the option with `id` among `options`.
pub fn config_option<'a>(options: &'a [ConfigOption], id: &str) -> Option<&'a ConfigOption> {
    options.iter().find(|option| option.id == id)
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SetConfigOptionRequest {
    pub session_id: String,
    pub config_id: String,
    pub value: String,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SetConfigOptionResponse {
    #[serde(default, deserialize_with = "lenient_options")]
    pub config_options: Vec<ConfigOption>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ListSessionsRequest {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cursor: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ListSessionsResponse {
    #[serde(default)]
    pub sessions: Vec<SessionInfo>,
    #[serde(default)]
    pub next_cursor: Option<String>,
}

/// A stored conversation, as `session/list` reports it.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionInfo {
    pub session_id: String,
    pub cwd: String,
    #[serde(default)]
    pub title: Option<String>,
    /// RFC 3339.
    #[serde(default)]
    pub updated_at: Option<String>,
    #[serde(default)]
    pub additional_directories: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PromptRequest {
    pub session_id: String,
    pub prompt: Vec<ContentBlock>,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PromptResponse {
    pub stop_reason: String,
    #[serde(default)]
    pub usage: Option<PromptUsage>,
}

/// Token counts Antigravity reports for a turn.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PromptUsage {
    #[serde(default)]
    pub input_tokens: i64,
    #[serde(default)]
    pub output_tokens: i64,
    #[serde(default)]
    pub cached_read_tokens: i64,
    #[serde(default)]
    pub cached_write_tokens: i64,
    #[serde(default)]
    pub thought_tokens: i64,
    #[serde(default)]
    pub total_tokens: i64,
}

/// Why a prompt turn ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StopReason {
    EndTurn,
    MaxTokens,
    MaxTurnRequests,
    Refusal,
    Cancelled,
    Other,
}

impl PromptResponse {
    pub fn stop(&self) -> StopReason {
        match self.stop_reason.as_str() {
            "end_turn" => StopReason::EndTurn,
            "max_tokens" => StopReason::MaxTokens,
            "max_turn_requests" => StopReason::MaxTurnRequests,
            "refusal" => StopReason::Refusal,
            "cancelled" => StopReason::Cancelled,
            _ => StopReason::Other,
        }
    }
}

/// Content in prompts, messages, and tool output.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ContentBlock {
    Text {
        text: String,
    },
    Image {
        #[serde(default)]
        data: String,
        #[serde(default, rename = "mimeType")]
        mime_type: String,
    },
    ResourceLink {
        uri: String,
        #[serde(default)]
        name: String,
    },
    #[serde(other)]
    Other,
}

impl ContentBlock {
    pub fn text(&self) -> Option<&str> {
        match self {
            Self::Text { text } => Some(text),
            Self::Image { .. } | Self::ResourceLink { .. } | Self::Other => None,
        }
    }
}

/// A `session/update` notification.
#[derive(Debug, Clone, PartialEq)]
pub struct SessionNotification {
    pub session_id: String,
    pub update: SessionUpdate,
}

impl SessionNotification {
    /// Decodes the params of a `session/update`. An update Azel cannot read
    /// becomes [`SessionUpdate::Other`].
    pub fn from_params(params: Value) -> Option<Self> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Raw {
            session_id: String,
            update: Value,
        }
        let raw: Raw = serde_json::from_value(params).ok()?;
        let update = serde_json::from_value(raw.update).unwrap_or_else(|error| {
            tracing::debug!("unrecognized Antigravity session update: {error}");
            SessionUpdate::Other
        });
        Some(Self {
            session_id: raw.session_id,
            update,
        })
    }
}

/// What changed in a session.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(tag = "sessionUpdate", rename_all = "snake_case")]
pub enum SessionUpdate {
    UserMessageChunk {
        content: ContentBlock,
    },
    AgentMessageChunk {
        content: ContentBlock,
        #[serde(default, rename = "messageId")]
        message_id: Option<String>,
    },
    AgentThoughtChunk {
        content: ContentBlock,
        #[serde(default, rename = "messageId")]
        message_id: Option<String>,
    },
    ToolCall(ToolCall),
    ToolCallUpdate(ToolCall),
    Plan {
        #[serde(default)]
        entries: Vec<PlanEntry>,
    },
    AvailableCommandsUpdate {
        #[serde(default, rename = "availableCommands")]
        available_commands: Vec<AvailableCommand>,
    },
    CurrentModeUpdate {
        #[serde(rename = "currentModeId")]
        current_mode_id: String,
    },
    ConfigOptionUpdate {
        #[serde(
            default,
            rename = "configOptions",
            deserialize_with = "lenient_options"
        )]
        config_options: Vec<ConfigOption>,
    },
    SessionInfoUpdate {
        #[serde(default)]
        title: Option<String>,
    },
    UsageUpdate {
        #[serde(default)]
        used: i64,
        #[serde(default)]
        size: i64,
    },
    #[serde(other)]
    Other,
}

/// A tool call, or the fields of one that changed. Every field but the ID
/// is optional in an update.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ToolCall {
    pub tool_call_id: String,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub kind: Option<String>,
    #[serde(default)]
    pub status: Option<String>,
    /// The tool's own name, which Antigravity adds, such as `run_command`.
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default, deserialize_with = "lenient_tool_content")]
    pub content: Option<Vec<ToolCallContent>>,
    #[serde(default)]
    pub locations: Option<Vec<ToolCallLocation>>,
    #[serde(default)]
    pub raw_input: Option<Value>,
    #[serde(default)]
    pub raw_output: Option<Value>,
}

impl ToolCall {
    /// Applies the fields an update carries.
    pub fn merge(&mut self, update: ToolCall) {
        let ToolCall {
            tool_call_id: _,
            title,
            kind,
            status,
            name,
            content,
            locations,
            raw_input,
            raw_output,
        } = update;
        self.title = title.or(self.title.take());
        self.kind = kind.or(self.kind.take());
        self.status = status.or(self.status.take());
        self.name = name.or(self.name.take());
        self.content = content.or(self.content.take());
        self.locations = locations.or(self.locations.take());
        self.raw_input = raw_input.or(self.raw_input.take());
        self.raw_output = raw_output.or(self.raw_output.take());
    }

    pub fn status(&self) -> ToolCallStatus {
        match self.status.as_deref() {
            Some("pending") => ToolCallStatus::Pending,
            Some("completed") => ToolCallStatus::Completed,
            Some("failed") => ToolCallStatus::Failed,
            _ => ToolCallStatus::InProgress,
        }
    }

    pub fn kind(&self) -> ToolKind {
        match self.kind.as_deref() {
            Some("read") => ToolKind::Read,
            Some("edit") => ToolKind::Edit,
            Some("delete") => ToolKind::Delete,
            Some("move") => ToolKind::Move,
            Some("search") => ToolKind::Search,
            Some("execute") => ToolKind::Execute,
            Some("think") => ToolKind::Think,
            Some("fetch") => ToolKind::Fetch,
            _ => ToolKind::Other,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ToolCallStatus {
    Pending,
    InProgress,
    Completed,
    Failed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ToolKind {
    Read,
    Edit,
    Delete,
    Move,
    Search,
    Execute,
    Think,
    Fetch,
    Other,
}

/// What a tool call produced.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ToolCallContent {
    Content {
        content: ContentBlock,
    },
    Diff {
        path: String,
        #[serde(default, rename = "oldText")]
        old_text: Option<String>,
        #[serde(default, rename = "newText")]
        new_text: String,
    },
    #[serde(other)]
    Other,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ToolCallLocation {
    pub path: String,
    #[serde(default)]
    pub line: Option<u32>,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PlanEntry {
    pub content: String,
    #[serde(default)]
    pub status: String,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AvailableCommand {
    pub name: String,
    #[serde(default)]
    pub description: String,
}

/// A `session/request_permission` request from the agent.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RequestPermission {
    pub session_id: String,
    pub tool_call: ToolCall,
    #[serde(default)]
    pub options: Vec<PermissionOption>,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PermissionOption {
    pub option_id: String,
    #[serde(default)]
    pub name: String,
    pub kind: String,
}

/// How the user answered a permission request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PermissionOutcome {
    Selected(String),
    /// The turn was cancelled before the user answered.
    Cancelled,
}

impl PermissionOutcome {
    pub fn to_result(&self) -> Value {
        match self {
            Self::Selected(option_id) => {
                serde_json::json!({"outcome": {"outcome": "selected", "optionId": option_id}})
            }
            Self::Cancelled => serde_json::json!({"outcome": {"outcome": "cancelled"}}),
        }
    }
}

fn lenient_options<'de, D>(deserializer: D) -> Result<Vec<ConfigOption>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let values = Option::<Vec<Value>>::deserialize(deserializer)?.unwrap_or_default();
    Ok(values
        .into_iter()
        .filter_map(|value| serde_json::from_value(value).ok())
        .collect())
}

/// Select options can list their values directly or in named groups.
fn flat_choices<'de, D>(deserializer: D) -> Result<Vec<ConfigChoice>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let values = Option::<Vec<Value>>::deserialize(deserializer)?.unwrap_or_default();
    let mut choices = Vec::new();
    for value in values {
        match value.get("options").and_then(Value::as_array) {
            Some(group) => choices.extend(
                group
                    .iter()
                    .filter_map(|choice| serde_json::from_value(choice.clone()).ok()),
            ),
            None => choices.extend(serde_json::from_value(value).ok()),
        }
    }
    Ok(choices)
}

fn lenient_tool_content<'de, D>(deserializer: D) -> Result<Option<Vec<ToolCallContent>>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let Some(values) = Option::<Vec<Value>>::deserialize(deserializer)? else {
        return Ok(None);
    };
    Ok(Some(
        values
            .into_iter()
            .map(|value| serde_json::from_value(value).unwrap_or(ToolCallContent::Other))
            .collect(),
    ))
}

#[cfg(test)]
#[path = "protocol_tests.rs"]
mod tests;
