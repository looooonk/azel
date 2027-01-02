//! Backend behavior used by the shell tests, grouped like the production implementations.

mod accounts;
mod sessions;
mod settings;
mod turns;

use super::*;

impl backend::AppShellBackend for RecordingBackend {
    fn workspace_request_in_background(
        &self,
        _thread_id: ThreadId,
        request: crate::app_shell::workspace_requests::WorkspaceRequest,
    ) -> impl std::future::Future<
        Output = Result<crate::app_shell::workspace_requests::WorkspaceResponse>,
    > + Send
    + 'static {
        std::future::ready(match request {
            crate::app_shell::workspace_requests::WorkspaceRequest::Plan(mode) => {
                Ok(crate::app_shell::workspace_requests::WorkspaceResponse::Mode(mode))
            }
            _ => Err(color_eyre::eyre::eyre!("workspace request not configured")),
        })
    }

    async fn next_event(&mut self) -> Option<AppServerEvent> {
        if let Some(event) = self
            .events
            .lock()
            .expect("event queue should lock")
            .pop_front()
        {
            return Some(event);
        }
        if self.disconnect_when_events_empty {
            return None;
        }
        std::future::pending().await
    }

    fn uses_remote_workspace(&self) -> bool {
        self.remote_workspace
    }

    fn uses_embedded_app_server(&self) -> bool {
        self.embedded_app_server
    }

    fn verify_user_in_background(
        &self,
        _request_id: RequestId,
        _params: codex_app_server_protocol::UserVerificationVerifyParams,
        _cancelled: tokio_util::sync::CancellationToken,
    ) -> impl std::future::Future<
        Output = Result<codex_app_server_protocol::UserVerificationVerifyResponse>,
    > + Send
    + 'static {
        std::future::ready(Err(color_eyre::eyre::eyre!(
            "no device verifier configured in recording backend"
        )))
    }

    async fn resolve_server_request(
        &self,
        request_id: RequestId,
        result: serde_json::Value,
    ) -> std::io::Result<()> {
        self.resolved_requests
            .lock()
            .expect("resolved requests should lock")
            .push((request_id.clone(), result));
        self.push(RecordedBackendCall::Resolve(request_id));
        if let Some(error) = self.take_action_error() {
            return Err(std::io::Error::other(error));
        }
        Ok(())
    }

    fn resolve_server_request_in_background(
        &self,
        request_id: RequestId,
        result: serde_json::Value,
    ) -> impl std::future::Future<Output = std::io::Result<()>> + Send + 'static {
        let backend = self.clone();
        async move { backend.resolve_server_request(request_id, result).await }
    }

    async fn reject_server_request(
        &self,
        request_id: RequestId,
        error: JSONRPCErrorError,
    ) -> std::io::Result<()> {
        self.push(RecordedBackendCall::Reject {
            request_id,
            message: error.message,
        });
        Ok(())
    }

    async fn shutdown(self) -> std::io::Result<()> {
        self.push(RecordedBackendCall::Shutdown);
        Ok(())
    }
}
