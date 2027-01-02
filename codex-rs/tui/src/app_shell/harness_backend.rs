//! Routes the shell's backend calls to Codex, Claude Code, or Antigravity.
//!
//! Each thread belongs to one harness. Calls that name a thread go to that
//! thread's harness; account, config, and workspace calls go to Codex, except
//! where a bridged harness has its own equivalent. Events from every harness
//! come out of one ordered stream, so the shell renders them the same way.
//!
//! The accounts, sessions, settings and turns modules implement the
//! corresponding backend traits. Shared ownership rules live in routing.

mod accounts;
mod antigravity_side;
mod antigravity_workspace;
mod claude_side;
mod routing;
mod sessions;
mod settings;
#[cfg(test)]
mod thread_fixtures;
mod thread_list;
mod thread_lookup;
mod turns;
mod workspace;

use super::backend::AppShellBackend;
use super::workspace_requests::WorkspaceRequest;
use super::workspace_requests::WorkspaceResponse;
use crate::app_server_session::AppServerSession;
use crate::harness::Harness;
use crate::legacy_core::config::Config;
use antigravity_side::AntigravitySide;
use azel_antigravity_bridge::AntigravityHost;
use azel_claude_bridge::ClaudeHost;
use azel_claude_bridge::HostEvent;
use claude_side::ClaudeSide;
use codex_app_server_client::AppServerEvent;
use codex_app_server_protocol::JSONRPCErrorError;
use codex_app_server_protocol::RequestId;
use codex_app_server_protocol::ServerNotification;
use codex_protocol::ThreadId;
use color_eyre::Result;
use futures::future::BoxFuture;
use std::future::Future;
use tokio::sync::mpsc;

/// Codex, Claude Code, and Antigravity behind one shell backend.
pub(super) struct HarnessBackend {
    codex: AppServerSession,
    claude: ClaudeSide,
    claude_events: mpsc::UnboundedReceiver<HostEvent>,
    antigravity: AntigravitySide,
    antigravity_events: mpsc::UnboundedReceiver<azel_antigravity_bridge::HostEvent>,
}

impl HarnessBackend {
    pub(super) fn new(codex: AppServerSession, config: &Config) -> Self {
        let (host, claude_events) = ClaudeHost::new(&config.codex_home.join("azel"));
        let claude = ClaudeSide::new(host, config.cwd.clone());
        // Learn Claude Code's models and limits before the user switches to it.
        let warm = claude.clone();
        let cwd = config.cwd.clone();
        tokio::spawn(async move {
            if let Err(error) = warm.host.warm_up(&cwd).await {
                tracing::info!("Claude Code is unavailable: {error}");
            }
        });
        // Antigravity starts only when a session list or session needs it.
        let (host, antigravity_events) = AntigravityHost::new(&config.codex_home.join("azel"));
        let antigravity = AntigravitySide::new(host, config.cwd.clone());
        Self {
            codex,
            claude,
            claude_events,
            antigravity,
            antigravity_events,
        }
    }

    pub(super) fn codex(&self) -> &AppServerSession {
        &self.codex
    }

    fn translate_event(&self, event: HostEvent) -> AppServerEvent {
        match event {
            HostEvent::Notification(notification) => {
                if let ServerNotification::AccountRateLimitsUpdated(updated) = notification.as_ref()
                {
                    self.claude.host.note_rate_limits(&updated.rate_limits);
                }
                AppServerEvent::ServerNotification(notification)
            }
            HostEvent::Request(request) => AppServerEvent::ServerRequest(request),
        }
    }
}

impl AppShellBackend for HarnessBackend {
    fn workspace_request_in_background(
        &self,
        thread_id: ThreadId,
        request: WorkspaceRequest,
    ) -> impl Future<Output = Result<WorkspaceResponse>> + Send + 'static {
        let harness = routing::workspace_harness(&request, self.harness_of(thread_id));
        let answer: BoxFuture<'static, Result<WorkspaceResponse>> = match harness {
            Harness::ClaudeCode => Box::pin(workspace::claude_request(
                self.claude.clone(),
                thread_id,
                request,
            )),
            Harness::Antigravity => Box::pin(antigravity_workspace::antigravity_request(
                self.antigravity.clone(),
                thread_id,
                request,
            )),
            Harness::Codex => Box::pin(AppShellBackend::workspace_request_in_background(
                &self.codex,
                thread_id,
                request,
            )),
        };
        answer
    }

    async fn next_event(&mut self) -> Option<AppServerEvent> {
        tokio::select! {
            event = self.codex.next_event() => event,
            Some(event) = self.claude_events.recv() => Some(self.translate_event(event)),
            Some(event) = self.antigravity_events.recv() => Some(match event {
                azel_antigravity_bridge::HostEvent::Notification(notification) => {
                    AppServerEvent::ServerNotification(notification)
                }
                azel_antigravity_bridge::HostEvent::Request(request) => {
                    AppServerEvent::ServerRequest(request)
                }
            }),
        }
    }

    fn uses_remote_workspace(&self) -> bool {
        AppShellBackend::uses_remote_workspace(&self.codex)
    }

    fn uses_embedded_app_server(&self) -> bool {
        AppShellBackend::uses_embedded_app_server(&self.codex)
    }

    fn app_server_request_handle(&self) -> Option<codex_app_server_client::AppServerRequestHandle> {
        AppShellBackend::app_server_request_handle(&self.codex)
    }

    fn claude_host(&self) -> Option<ClaudeHost> {
        Some(self.claude.host.clone())
    }

    fn antigravity_host(&self) -> Option<AntigravityHost> {
        Some(self.antigravity.host.clone())
    }

    fn verify_user_in_background(
        &self,
        request_id: RequestId,
        params: codex_app_server_protocol::UserVerificationVerifyParams,
        cancelled: tokio_util::sync::CancellationToken,
    ) -> impl Future<Output = Result<codex_app_server_protocol::UserVerificationVerifyResponse>>
    + Send
    + 'static {
        AppShellBackend::verify_user_in_background(&self.codex, request_id, params, cancelled)
    }

    async fn resolve_server_request(
        &self,
        request_id: RequestId,
        result: serde_json::Value,
    ) -> std::io::Result<()> {
        self.resolve_server_request_in_background(request_id, result)
            .await
    }

    fn resolve_server_request_in_background(
        &self,
        request_id: RequestId,
        result: serde_json::Value,
    ) -> impl Future<Output = std::io::Result<()>> + Send + 'static {
        let resolved: BoxFuture<'static, std::io::Result<()>> =
            match routing::request_harness(&request_id) {
                Harness::ClaudeCode => {
                    let host = self.claude.host.clone();
                    Box::pin(async move {
                        host.resolve(&request_id, result)
                            .await
                            .map_err(std::io::Error::other)
                    })
                }
                Harness::Antigravity => {
                    let host = self.antigravity.host.clone();
                    Box::pin(async move {
                        host.resolve(&request_id, result)
                            .await
                            .map_err(std::io::Error::other)
                    })
                }
                Harness::Codex => Box::pin(AppShellBackend::resolve_server_request_in_background(
                    &self.codex,
                    request_id,
                    result,
                )),
            };
        resolved
    }

    async fn reject_server_request(
        &self,
        request_id: RequestId,
        error: JSONRPCErrorError,
    ) -> std::io::Result<()> {
        match routing::request_harness(&request_id) {
            Harness::ClaudeCode => self
                .claude
                .host
                .reject(&request_id, error.message)
                .await
                .map_err(std::io::Error::other),
            Harness::Antigravity => self
                .antigravity
                .host
                .reject(&request_id)
                .await
                .map_err(std::io::Error::other),
            Harness::Codex => {
                AppShellBackend::reject_server_request(&self.codex, request_id, error).await
            }
        }
    }

    async fn shutdown(self) -> std::io::Result<()> {
        self.claude.host.shutdown().await;
        self.antigravity.host.shutdown().await;
        AppShellBackend::shutdown(self.codex).await
    }
}

#[cfg(test)]
#[path = "harness_backend_tests.rs"]
mod tests;
