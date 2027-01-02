//! The `agy acp` processes, and how what they send reaches the sessions.

use super::AntigravityHost;
use super::BridgeError;
use super::Inner;
use super::Launcher;
use super::Pooled;
use super::lock;
use crate::approvals;
use crate::approvals::ANTIGRAVITY_REQUEST_PREFIX;
use crate::approvals::Prompt;
use crate::catalog::AntigravityCatalog;
use crate::translate::now_ms;
use azel_antigravity::AcpClient;
use azel_antigravity::Handler;
use azel_antigravity::Incoming;
use azel_antigravity::RpcRequestId;
use azel_antigravity::ToolPermissions;
use azel_antigravity::protocol::PermissionOutcome;
use azel_antigravity::protocol::RequestPermission;
use azel_antigravity::protocol::SessionNotification;
use azel_antigravity::protocol::SessionUpdate;
use codex_app_server_protocol::RequestId;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ServerRequestResolvedNotification;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::path::Path;
use std::sync::Arc;
use std::sync::Weak;

impl AntigravityHost {
    /// The process for a working directory, started if none is running.
    pub(super) async fn client_for(
        &self,
        cwd: &Path,
        permissions: ToolPermissions,
    ) -> Result<Pooled, BridgeError> {
        let key = (cwd.to_path_buf(), permissions);
        if let Some(pooled) = lock(&self.inner.state).clients.get(&key)
            && !pooled.client.is_closed()
        {
            return Ok(pooled.clone());
        }
        let generation = {
            let mut state = lock(&self.inner.state);
            state.next_generation += 1;
            state.next_generation
        };
        let handler = handler(Arc::downgrade(&self.inner), generation);
        let client = match &self.inner.launcher {
            Launcher::Installed(_) => {
                let binary = self.binary().await?;
                AcpClient::spawn(&binary, cwd, permissions, handler).await?
            }
            #[cfg(test)]
            Launcher::Test { connect, .. } => {
                connect(cwd.to_path_buf(), permissions, handler).await?
            }
        };
        let client = match &self.inner.agent_server {
            Some(server) => client.with_agent_server(server.clone()),
            None => client,
        };
        let pooled = Pooled {
            client: Arc::new(client),
            generation,
        };
        let mut state = lock(&self.inner.state);
        // A concurrent launch may already be serving a conversation.
        if let Some(existing) = state.clients.get(&key)
            && !existing.client.is_closed()
        {
            return Ok(existing.clone());
        }
        state.clients.insert(key, pooled.clone());
        Ok(pooled)
    }

    /// Any running process, or one started in `cwd`.
    pub(super) async fn any_client(&self, cwd: &Path) -> Result<Pooled, BridgeError> {
        let running = lock(&self.inner.state)
            .clients
            .values()
            .find(|pooled| !pooled.client.is_closed())
            .cloned();
        match running {
            Some(pooled) => Ok(pooled),
            None => self.client_for(cwd, ToolPermissions::Configured).await,
        }
    }

    /// Reads what the installed Antigravity offers from a new session it
    /// does not keep, since a session without a prompt is never saved.
    ///
    /// # Errors
    ///
    /// Fails when Antigravity cannot start or the user is not signed in.
    pub async fn warm_up(&self, cwd: &AbsolutePathBuf) -> Result<AntigravityCatalog, BridgeError> {
        let pooled = self
            .client_for(cwd.as_path(), ToolPermissions::Configured)
            .await?;
        let setup = pooled.client.new_session(cwd.as_path(), &[]).await?;
        let catalog = AntigravityCatalog::from_setup(&self.version(), &setup);
        if let Err(error) = pooled.client.close_session(&setup.session_id).await {
            tracing::debug!("could not close Antigravity's catalog session: {error}");
        }
        *lock(&self.inner.catalog) = Some(catalog);
        self.cached_catalog()
            .ok_or_else(|| BridgeError::Unsupported("Antigravity offered no settings".to_string()))
    }

    /// Stops every process.
    pub async fn shutdown(&self) {
        let clients: Vec<Pooled> = lock(&self.inner.state)
            .clients
            .drain()
            .map(|(_, pooled)| pooled)
            .collect();
        for pooled in clients {
            pooled.client.shutdown().await;
        }
    }
}

/// Routes what a process sends to the sessions open in it. Runs on the
/// process's reader task, in order, so a replay is complete before
/// `session/load` returns.
fn handler(inner: Weak<Inner>, generation: u64) -> Handler {
    Arc::new(move |incoming| {
        let Some(inner) = inner.upgrade() else {
            return;
        };
        let host = AntigravityHost { inner };
        match incoming {
            Incoming::Update(notification) => host.on_update(generation, &notification),
            Incoming::Permission { id, request } => host.on_permission(generation, id, &request),
            Incoming::Closed => host.on_closed(generation),
        }
    })
}

impl AntigravityHost {
    fn on_update(&self, generation: u64, notification: &SessionNotification) {
        let events = {
            let mut state = lock(&self.inner.state);
            if let SessionUpdate::AvailableCommandsUpdate { available_commands } =
                &notification.update
            {
                state.commands = available_commands.clone();
            }
            let Some(session) = state
                .sessions
                .get_mut(&notification.session_id)
                .filter(|session| session.attached == Some(generation))
            else {
                return;
            };
            if let SessionUpdate::ConfigOptionUpdate { config_options } = &notification.update
                && !config_options.is_empty()
            {
                session.options = config_options.clone();
            }
            session.translator.update(&notification.update)
        };
        self.emit(events);
    }

    fn on_permission(&self, generation: u64, id: RpcRequestId, request: &RequestPermission) {
        let mut state = lock(&self.inner.state);
        let client = state
            .clients
            .values()
            .find(|pooled| pooled.generation == generation)
            .map(|pooled| pooled.client.clone());
        let request_id = format!("{ANTIGRAVITY_REQUEST_PREFIX}{}", state.next_request);
        state.next_request += 1;
        let Some(session) = state
            .sessions
            .get_mut(&request.session_id)
            .filter(|session| session.attached == Some(generation))
        else {
            drop(state);
            // Nobody can answer for a session Azel does not show.
            if let Some(client) = client
                && let Err(error) = client.respond_permission(&id, &PermissionOutcome::Cancelled)
            {
                tracing::debug!("could not answer Antigravity's request: {error}");
            }
            return;
        };
        let turn_id = session
            .translator
            .running_turn_id()
            .unwrap_or_default()
            .to_string();
        let mut events = session.translator.permission_requested(&request.tool_call);
        let (server_request, kind) = approvals::present(
            RequestId::String(request_id.clone()),
            request,
            &turn_id,
            session.translator.cwd(),
            now_ms(),
        );
        state.prompts.insert(
            request_id,
            Prompt {
                thread_id: request.session_id.clone(),
                acp_request_id: id,
                tool_call_id: request.tool_call.tool_call_id.clone(),
                review: approvals::reviewable_tool(request),
                kind,
                options: request.options.clone(),
            },
        );
        drop(state);
        self.emit(events.drain(..));
        let _ = self
            .inner
            .events
            .send(crate::HostEvent::Request(Box::new(server_request)));
    }

    /// A process exited: its sessions must be reopened before their next
    /// prompt, and its permission requests can no longer be answered.
    fn on_closed(&self, generation: u64) {
        let resolved = {
            let mut state = lock(&self.inner.state);
            state
                .clients
                .retain(|_, pooled| pooled.generation != generation);
            let mut detached = Vec::new();
            for (id, session) in &mut state.sessions {
                if session.attached == Some(generation) {
                    session.attached = None;
                    detached.push(id.clone());
                }
            }
            state
                .prompts
                .extract_if(|_, prompt| detached.contains(&prompt.thread_id))
                .map(|(id, prompt)| resolved(prompt.thread_id, id))
                .collect::<Vec<_>>()
        };
        self.emit(resolved);
    }
}

/// Tells the interfaces a request no longer waits for an answer.
pub(super) fn resolved(thread_id: String, request_id: String) -> ServerNotification {
    ServerNotification::ServerRequestResolved(ServerRequestResolvedNotification {
        thread_id,
        request_id: RequestId::String(request_id),
    })
}
