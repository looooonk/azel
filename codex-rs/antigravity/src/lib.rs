//! Drives the separately installed Google Antigravity CLI for Azel.
//!
//! Azel runs the unmodified `agy` binary as an Agent Client Protocol (ACP)
//! server (`agy acp`) and speaks ACP version 1 to it over stdio, identifying
//! itself as Azel. Antigravity owns sign-in, account quota, the agent loop,
//! and tool decisions; Azel never reads Google credentials or calls Google
//! services itself. This crate owns everything that depends on the `agy`
//! binary: locating it, checking that it offers ACP, and the protocol, so
//! presentation code never has to.
//!
//! See <https://antigravity.google/docs/ide/extensions/acp/> for the server's
//! documented behavior.

mod binary;
mod client;
mod connection;
mod error;
pub mod protocol;
#[cfg(test)]
mod test_support;

pub use binary::AntigravityBinary;
pub use binary::TESTED_VERSION;
pub use binary::data_home;
pub use client::AcpClient;
pub use client::CLIENT_NAME;
pub use client::PromptFuture;
pub use client::SessionSetup;
pub use connection::Handler;
pub use connection::Incoming;
pub use connection::RpcRequestId;
pub use error::AntigravityError;
pub use error::RpcError;
pub use error::RpcErrorKind;
