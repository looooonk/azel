use super::ShellState;
use super::backend::AppShellBackend;
use codex_app_server_client::AppServerEvent;
use codex_app_server_protocol::CurrentTimeReadResponse;
use codex_app_server_protocol::JSONRPCErrorError;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ServerRequest;
use codex_app_server_protocol::TurnStatus;
use color_eyre::Result;
use color_eyre::eyre::WrapErr;

mod notifications;

const UNSUPPORTED_REQUEST_ERROR: i64 = -32000;

impl ShellState {
    pub(super) async fn apply_session_event<S: AppShellBackend>(
        &mut self,
        app_server: &mut S,
        event: AppServerEvent,
        visibility: super::session_events::Visibility,
    ) -> Result<()> {
        self.drain_agent_history_updates();
        match event {
            AppServerEvent::Lagged { skipped } => {
                self.output_rate.invalidate_timing();
                let refreshed_reverted_session = self.handle_reverted_thread_lag(app_server).await;
                tracing::debug!(skipped, "skipped best-effort backend events");
                self.diff_store.mark_history_truncated();
                self.refresh_open_diff_view();
                self.mark_workspace_status_refresh_due();
                if !refreshed_reverted_session {
                    self.request_queue_hydration(app_server);
                }
            }
            AppServerEvent::ServerNotification(notification) => {
                let notification = *notification;
                if let ServerNotification::ExternalAgentConfigImportCompleted(notification) =
                    &notification
                    && app_server.consume_external_agent_config_import_completion()
                {
                    self.report_external_agent_import_finished(notification);
                    return Ok(());
                }
                let refresh_queue = matches!(
                    &notification,
                    ServerNotification::ThreadQueueChanged(changed)
                        if changed.thread_id == self.thread_id.to_string()
                );
                let reverted_current = matches!(
                    &notification,
                    ServerNotification::ThreadReverted(reverted)
                        if reverted.thread_id == self.thread_id.to_string()
                );
                if reverted_current {
                    self.handle_current_thread_reverted(app_server).await;
                }
                let account_login_completed = matches!(&notification, ServerNotification::AccountLoginCompleted(login) if login.success);
                if visibility == super::session_events::Visibility::Background
                    && let ServerNotification::TurnCompleted(done) = &notification
                    && done.turn.status != TurnStatus::InProgress
                    && self.agent_activity.is_root_thread(&done.thread_id)
                    && self.last_finished_turn.as_deref() != Some(&done.turn.id)
                {
                    self.unread_completion = true;
                }
                self.handle_notification(notification);
                if account_login_completed {
                    let thread_id = self.thread_id;
                    let request = app_server.workspace_request_in_background(
                        thread_id,
                        super::workspace_requests::WorkspaceRequest::Account {
                            command: super::workspace_requests::AccountCommand::Refresh,
                            provider: self.model_provider_id.clone(),
                        },
                    );
                    self.start_backend_action(
                        super::backend_actions::ActionGroup::Workspace,
                        "refreshing account",
                        async move {
                            super::backend_actions::BackendActionResult::model_refresh(
                                thread_id,
                                request.await,
                            )
                        },
                    );
                }
                if refresh_queue {
                    self.request_queue_hydration(app_server);
                }
            }
            AppServerEvent::ServerRequest(request) => {
                if request_thread_id(&request).is_some_and(|id| self.recap.owns_thread(&id)) {
                    app_server
                        .reject_server_request(
                            request.id().clone(),
                            JSONRPCErrorError {
                                code: UNSUPPORTED_REQUEST_ERROR,
                                message:
                                    "Interactive requests are unavailable while generating a recap"
                                        .to_string(),
                                data: None,
                            },
                        )
                        .await?;
                } else {
                    self.handle_server_request(app_server, *request).await?;
                }
            }
            AppServerEvent::Disconnected { message } => {
                self.output_rate.invalidate_timing();
                self.recap = super::recap::RecapState::default();
                self.disconnect_voice();
                self.status = "disconnected".to_string();
                self.push_error(message);
            }
        }
        if self.workspace_status_refresh_due && self.active_turn_id.is_none() {
            self.start_workspace_status_refresh();
        }
        self.maybe_start_goal_rate_limit_recovery(app_server);
        Ok(())
    }

    async fn handle_server_request<S>(
        &mut self,
        app_server: &mut S,
        request: ServerRequest,
    ) -> Result<()>
    where
        S: AppShellBackend,
    {
        if let Some(thread_id) = request_thread_id(&request) {
            if thread_id != self.thread_id.to_string() && !self.is_active_agent_thread(&thread_id) {
                self.reject_request_with_message(
                    app_server,
                    request.id().clone(),
                    format!("interactive request belongs to inactive thread {thread_id}"),
                )
                .await?;
                return Ok(());
            }
            if thread_id == self.thread_id.to_string()
                && !matches!(&request, ServerRequest::CurrentTimeRead { .. })
            {
                self.mark_thread_revert_hydration_stale();
            }
        }
        if let ServerRequest::CurrentTimeRead { request_id, .. } = &request {
            let result = serde_json::to_value(CurrentTimeReadResponse {
                current_time_at: chrono::Utc::now().timestamp(),
            })?;
            let response =
                app_server.resolve_server_request_in_background(request_id.clone(), result);
            self.backend_actions.start(None, async move {
                super::backend_actions::BackendActionResult::CurrentTime {
                    result: response.await,
                }
            });
            return Ok(());
        }
        match super::PendingInteractiveRequest::from_request(&request) {
            Ok(Some(pending)) => match self.receive_interactive_request(pending) {
                Ok(()) => {
                    self.sync_composer_queue_edits(app_server);
                    Ok(())
                }
                Err(pending) => {
                    self.reject_request_with_message(
                        app_server,
                        request.id().clone(),
                        format!(
                            "interactive request queue is full: {}",
                            pending.transcript_title()
                        ),
                    )
                    .await
                }
            },
            Ok(None) => self.reject_unsupported_request(app_server, request).await,
            Err(message) => {
                self.reject_request_with_message(app_server, request.id().clone(), message)
                    .await
            }
        }
    }

    async fn reject_unsupported_request<S>(
        &mut self,
        app_server: &mut S,
        request: ServerRequest,
    ) -> Result<()>
    where
        S: AppShellBackend,
    {
        let request_id = request.id().clone();
        let message = format!(
            "unsupported interactive request: {}",
            request_name(&request)
        );
        self.reject_request_with_message(app_server, request_id, message)
            .await
    }

    async fn reject_request_with_message<S>(
        &mut self,
        app_server: &mut S,
        request_id: codex_app_server_protocol::RequestId,
        message: String,
    ) -> Result<()>
    where
        S: AppShellBackend,
    {
        self.push_error(message.clone());
        app_server
            .reject_server_request(
                request_id,
                JSONRPCErrorError {
                    code: UNSUPPORTED_REQUEST_ERROR,
                    data: None,
                    message,
                },
            )
            .await
            .wrap_err("failed to reject unsupported app-server request")
    }
}

pub(super) fn request_thread_id(request: &ServerRequest) -> Option<String> {
    match request {
        ServerRequest::CommandExecutionRequestApproval { params, .. } => {
            Some(params.thread_id.clone())
        }
        ServerRequest::FileChangeRequestApproval { params, .. } => Some(params.thread_id.clone()),
        ServerRequest::ToolRequestUserInput { params, .. } => Some(params.thread_id.clone()),
        ServerRequest::McpServerElicitationRequest { params, .. } => Some(params.thread_id.clone()),
        ServerRequest::PermissionsRequestApproval { params, .. } => Some(params.thread_id.clone()),
        ServerRequest::DynamicToolCall { params, .. } => Some(params.thread_id.clone()),
        ServerRequest::CurrentTimeRead { params, .. } => Some(params.thread_id.clone()),
        ServerRequest::ApplyPatchApproval { params, .. } => {
            Some(params.conversation_id.to_string())
        }
        ServerRequest::ExecCommandApproval { params, .. } => {
            Some(params.conversation_id.to_string())
        }
        ServerRequest::ChatgptAuthTokensRefresh { .. }
        | ServerRequest::AttestationGenerate { .. } => None,
    }
}

fn request_name(request: &ServerRequest) -> &'static str {
    match request {
        ServerRequest::ExecCommandApproval { .. } => "command approval",
        ServerRequest::CommandExecutionRequestApproval { .. } => "command execution approval",
        ServerRequest::FileChangeRequestApproval { .. } => "file change approval",
        ServerRequest::ApplyPatchApproval { .. } => "apply patch approval",
        ServerRequest::PermissionsRequestApproval { .. } => "permissions approval",
        ServerRequest::ToolRequestUserInput { .. } => "tool user input",
        ServerRequest::DynamicToolCall { .. } => "dynamic tool call",
        ServerRequest::McpServerElicitationRequest { .. } => "mcp elicitation",
        ServerRequest::ChatgptAuthTokensRefresh { .. } => "chatgpt auth refresh",
        ServerRequest::CurrentTimeRead { .. } => "current time read",
        ServerRequest::AttestationGenerate { .. } => "attestation generation",
    }
}
