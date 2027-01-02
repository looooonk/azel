//! Event stream and request handling for a direct Codex connection.

use super::AppShellBackend;
use crate::app_server_session::AppServerSession;
use codex_app_server_client::AppServerEvent;
use codex_app_server_protocol::RequestId;
use codex_protocol::ThreadId;
use color_eyre::Result;

impl AppShellBackend for AppServerSession {
    fn workspace_request_in_background(
        &self,
        thread_id: ThreadId,
        request: crate::app_shell::workspace_requests::WorkspaceRequest,
    ) -> impl std::future::Future<
        Output = Result<crate::app_shell::workspace_requests::WorkspaceResponse>,
    > + Send
    + 'static {
        crate::app_shell::workspace_requests::execute(self.request_handle(), thread_id, request)
    }

    async fn next_event(&mut self) -> Option<AppServerEvent> {
        AppServerSession::next_event(self).await
    }

    fn uses_remote_workspace(&self) -> bool {
        AppServerSession::uses_remote_workspace(self)
    }

    fn uses_embedded_app_server(&self) -> bool {
        AppServerSession::uses_embedded_app_server(self)
    }

    fn app_server_request_handle(&self) -> Option<codex_app_server_client::AppServerRequestHandle> {
        Some(AppServerSession::request_handle(self))
    }

    fn verify_user_in_background(
        &self,
        request_id: RequestId,
        params: codex_app_server_protocol::UserVerificationVerifyParams,
        cancelled: tokio_util::sync::CancellationToken,
    ) -> impl std::future::Future<
        Output = Result<codex_app_server_protocol::UserVerificationVerifyResponse>,
    > + Send
    + 'static {
        let handle = AppServerSession::request_handle(self);
        async move {
            let response = handle.request_typed(
                codex_app_server_protocol::ClientRequest::UserVerificationVerify {
                    request_id: request_id.clone(),
                    params,
                },
            );
            tokio::select! {
                biased;
                _ = cancelled.cancelled() => {
                    let _: std::result::Result<codex_app_server_protocol::UserVerificationCancelResponse, _> = handle.request_typed(codex_app_server_protocol::ClientRequest::UserVerificationCancel { request_id: RequestId::String(uuid::Uuid::new_v4().to_string()), params: codex_app_server_protocol::UserVerificationCancelParams { request_id } }).await;
                    Err(color_eyre::eyre::eyre!("device verification cancelled"))
                }
                result = response => Ok(result?),
            }
        }
    }

    async fn resolve_server_request(
        &self,
        request_id: RequestId,
        result: serde_json::Value,
    ) -> std::io::Result<()> {
        AppServerSession::resolve_server_request(self, request_id, result).await
    }

    fn resolve_server_request_in_background(
        &self,
        request_id: RequestId,
        result: serde_json::Value,
    ) -> impl std::future::Future<Output = std::io::Result<()>> + Send + 'static {
        let request_handle = AppServerSession::request_handle(self);
        async move {
            request_handle
                .resolve_server_request(request_id, result)
                .await
        }
    }

    async fn reject_server_request(
        &self,
        request_id: RequestId,
        error: codex_app_server_protocol::JSONRPCErrorError,
    ) -> std::io::Result<()> {
        AppServerSession::reject_server_request(self, request_id, error).await
    }

    async fn shutdown(self) -> std::io::Result<()> {
        AppServerSession::shutdown(self).await
    }
}
