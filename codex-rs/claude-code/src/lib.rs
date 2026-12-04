//! Drives the separately installed Claude Code binary for Azel.
//!
//! Azel treats Claude Code as an external, versioned dependency: it runs the
//! unmodified `claude` binary in headless mode and never reads Claude
//! credentials. This crate owns everything that depends on that binary's
//! command-line and wire contracts, plus a read-only index of the sessions it
//! stores under `~/.claude`, so presentation code never has to.
//!
//! Claude Code is closed source and has no upstream Azel can merge. Instead,
//! [`supported_versions`] records the releases this crate has been tested
//! against, and [`ClaudeCodeBinary`] checks an installation against that range
//! and against the flags headless sessions require before anything starts.

mod binary;
mod claude_home;
mod error;
mod launch;
pub mod protocol;
mod session;
#[cfg(test)]
mod test_support;
mod transcript;
mod version;

pub use binary::ClaudeCodeBinary;
pub use binary::REQUIRED_FLAGS;
pub use claude_home::ClaudeHome;
pub use claude_home::RunningSession;
pub use claude_home::SessionScan;
pub use claude_home::StoredSession;
pub use claude_home::TranscriptFile;
pub use error::ClaudeCodeError;
pub use launch::SessionLaunch;
pub use launch::SettingSource;
pub use session::ClaudeCodeController;
pub use session::ClaudeCodeSession;
pub use transcript::Growth;
pub use transcript::TranscriptCursor;
pub use transcript::TranscriptRead;
pub use transcript::is_generated_prompt;
pub use transcript::is_interrupt_marker;
pub use transcript::read_transcript;
pub use transcript::read_transcript_from;
pub use version::ClaudeCodeVersion;
pub use version::Compatibility;
pub use version::SupportedVersions;
pub use version::supported_versions;
