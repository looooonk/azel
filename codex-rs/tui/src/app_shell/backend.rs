//! Shell backend contracts. Each capability sits beside its direct Codex
//! implementation. The harness backend routes the same operations by owner,
//! and shell tests exercise them through a recording implementation.

mod accounts;
mod app_server;
mod sessions;
mod settings;
mod turns;

pub(super) use accounts::AccountBackend;
use codex_app_server_client::AppServerEvent;
use codex_app_server_protocol::RequestId;
use codex_protocol::ThreadId;
use color_eyre::Result;
pub(super) use sessions::SessionBackend;
pub(super) use sessions::ThreadRehydration;
pub(super) use settings::SettingsBackend;
use std::future::Future;
pub(super) use turns::AppShellTurnStart;
pub(super) use turns::AppShellTurnSteer;
pub(super) use turns::TurnBackend;
use uuid::Uuid;

/// The event loop owns the connection, workspace requests and approval replies.
/// Each narrower trait can also be used independently by a shell component.
pub(super) trait AppShellBackend:
    AccountBackend + SessionBackend + SettingsBackend + TurnBackend
{
    fn workspace_request_in_background(
        &self,
        thread_id: ThreadId,
        request: super::workspace_requests::WorkspaceRequest,
    ) -> impl Future<Output = Result<super::workspace_requests::WorkspaceResponse>> + Send + 'static;

    /// Waits for the next server event while preserving its original ordering.
    fn next_event(&mut self) -> impl Future<Output = Option<AppServerEvent>> + Send;

    fn uses_remote_workspace(&self) -> bool;

    fn uses_embedded_app_server(&self) -> bool;

    fn app_server_request_handle(&self) -> Option<codex_app_server_client::AppServerRequestHandle> {
        None
    }

    /// The Claude Code host, for actions only Claude Code sessions have.
    fn claude_host(&self) -> Option<azel_claude_bridge::ClaudeHost> {
        None
    }

    /// The Antigravity host, for state only Antigravity sessions have.
    fn antigravity_host(&self) -> Option<azel_antigravity_bridge::AntigravityHost> {
        None
    }

    fn verify_user_in_background(
        &self,
        request_id: RequestId,
        params: codex_app_server_protocol::UserVerificationVerifyParams,
        cancelled: tokio_util::sync::CancellationToken,
    ) -> impl Future<Output = Result<codex_app_server_protocol::UserVerificationVerifyResponse>>
    + Send
    + 'static;

    fn resolve_server_request(
        &self,
        request_id: RequestId,
        result: serde_json::Value,
    ) -> impl Future<Output = std::io::Result<()>> + Send;

    fn resolve_server_request_in_background(
        &self,
        request_id: RequestId,
        result: serde_json::Value,
    ) -> impl Future<Output = std::io::Result<()>> + Send + 'static;

    fn reject_server_request(
        &self,
        request_id: RequestId,
        error: codex_app_server_protocol::JSONRPCErrorError,
    ) -> impl Future<Output = std::io::Result<()>> + Send;

    fn shutdown(self) -> impl Future<Output = std::io::Result<()>> + Send
    where
        Self: Sized;
}

pub(super) fn app_shell_request_id(prefix: &str) -> RequestId {
    RequestId::String(format!("{prefix}-{}", Uuid::new_v4()))
}

pub(super) async fn shutdown_app_shell_backend<S>(app_server: S) -> std::io::Result<()>
where
    S: AppShellBackend,
{
    app_server.shutdown().await
}
