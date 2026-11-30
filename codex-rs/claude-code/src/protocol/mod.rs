//! Typed view of Claude Code's headless stream-json protocol.
//!
//! In headless mode (`claude -p --input-format stream-json --output-format
//! stream-json`), every line on stdin and stdout is one JSON object. Messages
//! from Claude Code are [`OutputMessage`]s; messages Azel writes are
//! [`InputMessage`]s. Either side can send a control request, which the other
//! answers with exactly one control response carrying the same `request_id`.
//!
//! Decoding is deliberately lenient. Unknown message types, unknown fields, and
//! known types whose shape changed all decode to [`Unrecognized`] instead of
//! failing the stream, so a newer Claude Code release degrades what Azel can
//! display rather than breaking a running session. Only malformed JSON is an
//! error, because it means the stream itself is corrupt.

mod content;
mod control;
mod input;
mod output;

pub use content::ContentBlock;
pub use content::ContentDelta;
pub use content::Usage;
pub use control::AgentInfo;
pub use control::ControlResponse;
pub use control::HostRequest;
pub use control::InboundControlRequest;
pub use control::InitializeResponse;
pub use control::ModelInfo;
pub use control::PermissionMode;
pub use control::PermissionRequest;
pub use control::SlashCommand;
pub use input::ClaudeRequest;
pub use input::HostResponse;
pub use input::ImageSource;
pub use input::InputContent;
pub use input::InputMessage;
pub use input::PermissionDecision;
pub use input::UserTurn;
pub use output::ApiMessage;
pub use output::AssistantMessage;
pub use output::OutputMessage;
pub use output::PermissionDenied;
pub use output::RateLimitEvent;
pub use output::RateLimitInfo;
pub use output::ResultMessage;
pub use output::StreamEvent;
pub use output::StreamEventPayload;
pub use output::StreamMessageDelta;
pub use output::StreamMessageStart;
pub use output::SystemInit;
pub use output::SystemMessage;
pub use output::ToolProgress;
pub use output::Unrecognized;
pub use output::UnrecognizedReason;
pub use output::UserContent;
pub use output::UserMessage;

#[cfg(test)]
#[path = "fixture_tests.rs"]
mod fixture_tests;
