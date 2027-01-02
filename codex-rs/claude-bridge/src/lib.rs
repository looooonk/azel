//! Runs Claude Code sessions behind the same app-server vocabulary the TUI
//! uses for Codex.
//!
//! [`ClaudeHost`] starts headless `claude` processes through
//! `azel-claude-code`, reads stored sessions from `~/.claude`, and translates
//! everything into app-server threads, turns, items, notifications, and
//! approval requests. The TUI routes Claude Code threads here and renders
//! them with its existing views.

mod approvals;
mod history;
mod host;
mod items;
mod launch_slot;
mod live;
mod queue;
mod threads;
mod translate;
mod usage;
mod workspace;

pub use approvals::CLAUDE_REQUEST_PREFIX;
pub use approvals::MULTI_SELECT_QUESTION_PREFIX;
pub use approvals::TOOL_APPROVAL_PREFIX;
pub use approvals::is_claude_request;
pub use azel_claude_code::ClaudeCodeBinary;
pub use azel_claude_code::ClaudeHome;
pub use azel_claude_code::REQUIRED_FLAGS;
pub use azel_claude_code::protocol::AgentInfo;
pub use azel_claude_code::protocol::ClaudeRequest;
pub use azel_claude_code::protocol::ModelInfo;
pub use azel_claude_code::protocol::PermissionMode;
pub use azel_claude_code::protocol::SlashCommand;
pub use host::BridgeError;
pub use host::ClaudeCatalog;
pub use host::ClaudeHost;
pub use host::ClaudeThread;
pub use host::QueueOutcome;
pub use live::ThreadSettings;
pub use live::ULTRACODE_EFFORT;
pub use threads::CLAUDE_PROVIDER_ID;
pub use translate::BackgroundTask;
pub use translate::TaskKind;
pub use translate::TaskStatus;
pub use usage::CLAUDE_LIMIT_ID;
pub use usage::ClaudeRateLimits;
pub use usage::is_claude_model_limit;
pub use workspace::Workspace;

use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ServerRequest;

/// Something a Claude Code session reported, in app-server terms.
#[derive(Debug, Clone)]
pub enum HostEvent {
    Notification(Box<ServerNotification>),
    Request(Box<ServerRequest>),
}
