//! Messages Claude Code writes to stdout.

use super::content::ContentBlock;
use super::content::ContentDelta;
use super::content::Usage;
use super::content::content_list;
use super::content::type_name;
use super::control::ControlResponse;
use super::control::InboundControlRequest;
use super::control::PermissionMode;
use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::Value;

/// One line of Claude Code's stream-json output.
#[derive(Debug, Clone, PartialEq)]
pub enum OutputMessage {
    System(SystemMessage),
    Assistant(AssistantMessage),
    User(UserMessage),
    StreamEvent(StreamEvent),
    Result(ResultMessage),
    RateLimit(RateLimitEvent),
    ToolProgress(ToolProgress),
    /// A request Claude Code needs the host to answer, such as a permission prompt.
    ControlRequest(InboundControlRequest),
    /// Claude Code's answer to a request the host sent.
    ControlResponse(ControlResponse),
    /// Claude Code withdrew a request it sent earlier.
    ControlCancelRequest {
        request_id: String,
    },
    Unrecognized(Unrecognized),
}

/// A message Azel could not map to a known shape, kept verbatim.
#[derive(Debug, Clone, PartialEq)]
pub struct Unrecognized {
    pub kind: String,
    pub reason: UnrecognizedReason,
    pub raw: Value,
}

/// Why a message decoded to [`Unrecognized`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UnrecognizedReason {
    /// The `type` field names a message Azel does not model.
    UnknownType,
    /// The type is known but its shape changed; the string is the decode error.
    Malformed(String),
}

impl OutputMessage {
    /// Decodes one line of output.
    ///
    /// # Errors
    ///
    /// Fails only when the line is not a JSON object. Unknown or reshaped
    /// messages decode to [`OutputMessage::Unrecognized`].
    pub fn parse_line(line: &str) -> Result<Self, serde_json::Error> {
        serde_json::from_str::<serde_json::Map<String, Value>>(line)
            .map(|object| Self::from_value(Value::Object(object)))
    }

    fn from_value(raw: Value) -> Self {
        match type_name(&raw).as_str() {
            "system" => SystemMessage::from_value(raw),
            "assistant" => decode(raw, Self::Assistant),
            "user" => decode(raw, Self::User),
            "stream_event" => decode(raw, Self::StreamEvent),
            "result" => decode(raw, Self::Result),
            "rate_limit_event" => decode(raw, Self::RateLimit),
            "tool_progress" => decode(raw, Self::ToolProgress),
            "control_request" => decode(raw, Self::ControlRequest),
            "control_response" => decode(raw, |envelope: ResponseEnvelope| {
                Self::ControlResponse(envelope.response)
            }),
            "control_cancel_request" => {
                decode(raw, |cancel: CancelEnvelope| Self::ControlCancelRequest {
                    request_id: cancel.request_id,
                })
            }
            _ => Self::Unrecognized(Unrecognized {
                kind: type_name(&raw),
                reason: UnrecognizedReason::UnknownType,
                raw,
            }),
        }
    }
}

fn decode<T: DeserializeOwned>(raw: Value, wrap: impl FnOnce(T) -> OutputMessage) -> OutputMessage {
    match T::deserialize(&raw) {
        Ok(message) => wrap(message),
        Err(error) => OutputMessage::Unrecognized(Unrecognized {
            kind: type_name(&raw),
            reason: UnrecognizedReason::Malformed(error.to_string()),
            raw,
        }),
    }
}

#[derive(Deserialize)]
struct ResponseEnvelope {
    response: ControlResponse,
}

#[derive(Deserialize)]
struct CancelEnvelope {
    request_id: String,
}

/// A `system` message, distinguished by its `subtype`.
#[derive(Debug, Clone, PartialEq)]
pub enum SystemMessage {
    /// Sent at the start of each turn with the session's effective setup.
    Init(SystemInit),
    /// Claude Code changed activity, for example to `requesting` a model
    /// response, or changed the session's permission mode.
    Status {
        session_id: String,
        status: Option<String>,
        /// Set when the permission mode changed, including changes Claude
        /// Code makes itself, such as entering plan mode.
        permission_mode: Option<PermissionMode>,
    },
    /// A tool call was denied without asking the host.
    PermissionDenied(PermissionDenied),
    /// Any other subtype, kept verbatim.
    Other { subtype: String, raw: Value },
}

impl SystemMessage {
    fn from_value(raw: Value) -> OutputMessage {
        #[derive(Deserialize)]
        struct Status {
            session_id: String,
            status: Option<String>,
            #[serde(rename = "permissionMode", default)]
            permission_mode: Option<PermissionMode>,
        }
        let subtype = raw
            .get("subtype")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        match subtype.as_str() {
            "init" => decode(raw, |init| OutputMessage::System(Self::Init(init))),
            "status" => decode(raw, |status: Status| {
                OutputMessage::System(Self::Status {
                    session_id: status.session_id,
                    status: status.status,
                    permission_mode: status.permission_mode,
                })
            }),
            "permission_denied" => decode(raw, |denied| {
                OutputMessage::System(Self::PermissionDenied(denied))
            }),
            _ => OutputMessage::System(Self::Other { subtype, raw }),
        }
    }
}

/// The session setup Claude Code reports at the start of a turn.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct SystemInit {
    pub session_id: String,
    pub cwd: String,
    pub model: String,
    #[serde(rename = "permissionMode")]
    pub permission_mode: PermissionMode,
    #[serde(default)]
    pub claude_code_version: Option<String>,
    /// Where the session's credentials come from, such as `none` for a
    /// subscription sign-in. This is a label, never a credential.
    #[serde(rename = "apiKeySource", default)]
    pub api_key_source: Option<String>,
    #[serde(default)]
    pub tools: Vec<String>,
    #[serde(default)]
    pub slash_commands: Vec<String>,
}

/// A tool call Claude Code denied without asking the host.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct PermissionDenied {
    pub session_id: String,
    pub tool_name: String,
    pub tool_use_id: String,
    pub message: String,
}

/// A complete model response, emitted once per API message.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct AssistantMessage {
    pub session_id: String,
    pub uuid: String,
    /// Set when a subagent started by this tool call produced the message.
    #[serde(default)]
    pub parent_tool_use_id: Option<String>,
    pub message: ApiMessage,
}

/// The model response inside an [`AssistantMessage`].
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct ApiMessage {
    pub id: String,
    pub model: String,
    #[serde(deserialize_with = "content_list")]
    pub content: Vec<ContentBlock>,
    #[serde(default)]
    pub stop_reason: Option<String>,
    #[serde(default)]
    pub usage: Usage,
}

/// A user-role message, usually carrying tool results back to the model.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct UserMessage {
    pub session_id: String,
    #[serde(default)]
    pub uuid: Option<String>,
    #[serde(default)]
    pub parent_tool_use_id: Option<String>,
    pub message: UserContent,
    /// The tool's structured result, such as the patch for a file edit.
    #[serde(default)]
    pub tool_use_result: Option<Value>,
}

/// The content of a [`UserMessage`].
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct UserContent {
    #[serde(deserialize_with = "content_list")]
    pub content: Vec<ContentBlock>,
}

/// A raw streaming event from the model API, for incremental display.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct StreamEvent {
    pub session_id: String,
    #[serde(default)]
    pub parent_tool_use_id: Option<String>,
    pub event: StreamEventPayload,
}

/// The model API event inside a [`StreamEvent`].
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum StreamEventPayload {
    MessageStart {
        message: StreamMessageStart,
    },
    ContentBlockStart {
        index: u32,
        content_block: ContentBlock,
    },
    ContentBlockDelta {
        index: u32,
        delta: ContentDelta,
    },
    ContentBlockStop {
        index: u32,
    },
    MessageDelta {
        delta: StreamMessageDelta,
        #[serde(default)]
        usage: Usage,
    },
    MessageStop,
    #[serde(other)]
    Other,
}

/// The message header that opens a streamed response.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct StreamMessageStart {
    pub id: String,
    pub model: String,
}

/// Message-level changes near the end of a streamed response.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct StreamMessageDelta {
    #[serde(default)]
    pub stop_reason: Option<String>,
}

/// The end of a turn, with its outcome, cost, and usage.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct ResultMessage {
    /// `success`, or an error subtype such as `error_during_execution`.
    pub subtype: String,
    pub is_error: bool,
    pub session_id: String,
    #[serde(default)]
    pub result: Option<String>,
    #[serde(default)]
    pub num_turns: u32,
    #[serde(default)]
    pub duration_ms: u64,
    #[serde(default)]
    pub total_cost_usd: Option<f64>,
    #[serde(default)]
    pub stop_reason: Option<String>,
    #[serde(default)]
    pub usage: Usage,
    #[serde(default)]
    pub permission_denials: Vec<Value>,
    /// Per-model usage, keyed by model ID, including each model's `contextWindow`.
    #[serde(rename = "modelUsage", default)]
    pub model_usage: Value,
}

/// Subscription rate-limit state, emitted when it changes.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct RateLimitEvent {
    pub session_id: String,
    pub rate_limit_info: RateLimitInfo,
}

/// The rate-limit window that currently applies.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct RateLimitInfo {
    /// For example `allowed` or `rejected`.
    pub status: String,
    /// Unix seconds when the window resets.
    #[serde(rename = "resetsAt", default)]
    pub resets_at: Option<i64>,
    /// For example `five_hour` or `seven_day`.
    #[serde(rename = "rateLimitType", default)]
    pub rate_limit_type: Option<String>,
    #[serde(rename = "isUsingOverage", default)]
    pub is_using_overage: bool,
    /// Per-window detail keyed by window name, including `utilization`.
    #[serde(rename = "unifiedWindows", default)]
    pub windows: Value,
}

/// A heartbeat for a running tool call. It carries elapsed time, not output.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct ToolProgress {
    pub session_id: String,
    pub tool_use_id: String,
    pub tool_name: String,
    #[serde(default)]
    pub parent_tool_use_id: Option<String>,
    pub elapsed_time_seconds: u64,
}
