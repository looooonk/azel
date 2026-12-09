//! Runs Google Antigravity conversations behind the same app-server
//! vocabulary Azel uses for Codex and Claude Code.
//!
//! [`AntigravityHost`] starts the official `agy acp` server through
//! `azel-antigravity`, lists and reopens the conversations Antigravity
//! stores, and translates ACP session updates into app-server threads,
//! turns, items, notifications, and approval requests. It also reports the
//! account's quota from `agy usage` as rate-limit snapshots. The TUI and the
//! desktop server both route Antigravity sessions here, so the two
//! interfaces share one integration.

mod approvals;
mod catalog;
mod host;
mod input;
mod items;
mod store;
mod threads;
mod translate;
mod usage;

pub use approvals::ANTIGRAVITY_REQUEST_PREFIX;
pub use approvals::TOOL_APPROVAL_PREFIX;
pub use approvals::is_antigravity_request;
pub use azel_antigravity::AntigravityBinary;
pub use azel_antigravity::TESTED_VERSION;
pub use azel_antigravity::data_home;
pub use catalog::AntigravityCatalog;
pub use catalog::CatalogChoice;
pub use catalog::CatalogModel;
pub use host::AntigravityHost;
pub use host::BridgeError;
pub use host::ListFilter;
pub use host::QueueOutcome;
pub use store::AntigravitySettings;
pub use threads::ANTIGRAVITY_PROVIDER_ID;
pub use threads::AntigravityThread;
pub use usage::ANTIGRAVITY_LIMIT_ID;
pub use usage::is_antigravity_limit;

use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ServerRequest;

/// Something an Antigravity session reported, in app-server terms.
#[derive(Debug, Clone)]
pub enum HostEvent {
    Notification(Box<ServerNotification>),
    Request(Box<ServerRequest>),
}
