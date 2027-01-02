//! Attach conversations to an ACP worker without interleaving history replays.
//!
//! `session/load` streams the history over the worker's shared notification
//! channel. Once requested, that replay continues even if the reader goes away.
//! Keep the opening lock until the replay has been committed or discarded.

use super::AntigravityHost;
use super::BridgeError;
use super::Pooled;
use super::Session;
use super::lock;
use crate::AntigravitySettings;
use crate::translate::Translator;
use azel_antigravity::AcpClient;
use azel_antigravity::AntigravityError;
use azel_antigravity::RpcErrorKind;
use azel_antigravity::SessionSetup;
use azel_antigravity::ToolPermissions;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::path::PathBuf;
use std::sync::Arc;
use tokio::sync::OwnedSemaphorePermit;

/// Held by the caller through its settings update, and by any in-flight replay.
pub(super) struct SessionOpener {
    host: AntigravityHost,
    _permit: OwnedSemaphorePermit,
}

impl AntigravityHost {
    pub(super) async fn opening(&self) -> Result<Arc<SessionOpener>, BridgeError> {
        let permit = self
            .inner
            .attach
            .clone()
            .acquire_owned()
            .await
            .map_err(|_| BridgeError::Unsupported("Antigravity is shutting down".to_string()))?;
        Ok(Arc::new(SessionOpener {
            host: self.clone(),
            _permit: permit,
        }))
    }

    /// The working directory Antigravity lists for a conversation.
    async fn listed_cwd(
        &self,
        thread_id: &str,
        spawn_in: &AbsolutePathBuf,
    ) -> Option<AbsolutePathBuf> {
        let cached = lock(&self.inner.state)
            .listed
            .get(thread_id)
            .map(|info| info.cwd.clone());
        let cwd = match cached {
            Some(cwd) => cwd,
            None => {
                let pooled = self.any_client(spawn_in.as_path()).await.ok()?;
                let sessions = pooled.client.list_sessions().await.ok()?;
                let info = sessions
                    .into_iter()
                    .find(|info| info.session_id == thread_id)?;
                let cwd = info.cwd.clone();
                lock(&self.inner.state)
                    .listed
                    .insert(thread_id.to_string(), info);
                cwd
            }
        };
        AbsolutePathBuf::from_absolute_path(&cwd).ok()
    }
}

impl SessionOpener {
    /// Return a worker with the conversation open and the user's settings applied.
    pub(super) async fn attach(
        self: &Arc<Self>,
        thread_id: &str,
        fallback_cwd: AbsolutePathBuf,
        update: &AntigravitySettings,
    ) -> Result<Arc<AcpClient>, BridgeError> {
        let host = &self.host;
        let open = lock(&host.inner.state)
            .sessions
            .get(thread_id)
            .map(|session| {
                (
                    session.translator.cwd().clone(),
                    session.additional_dirs.clone(),
                    session.attached,
                    Some(session.permissions),
                )
            });
        let known = open.is_some();
        let (cwd, dirs, attached, last_permissions) = match open {
            Some(open) => open,
            None => {
                let dirs = lock(&host.inner.store)
                    .session(thread_id)
                    .map(|record| record.additional_dirs.clone())
                    .unwrap_or_default();
                let cwd = host
                    .listed_cwd(thread_id, &fallback_cwd)
                    .await
                    .unwrap_or(fallback_cwd);
                (cwd, dirs, None, None)
            }
        };
        let wanted = {
            let store = lock(&host.inner.store);
            store
                .settings(thread_id)
                .unwrap_or_else(|| store.defaults())
                .merged(update)
        };
        // Reading an open chat or changing its model cannot switch its approval policy,
        // including when another window has since saved different settings for that chat.
        let permissions = match (update.mode.as_ref(), last_permissions) {
            (None, Some(current)) => current,
            _ => wanted.tool_permissions(),
        };
        let pooled = host.client_for(cwd.as_path(), permissions).await?;
        if attached == Some(pooled.generation) {
            if update != &AntigravitySettings::default() {
                host.apply_settings(&pooled.client, thread_id, update)
                    .await?;
            }
            return Ok(pooled.client);
        }
        if !known {
            let opener = Arc::clone(self);
            let id = thread_id.to_string();
            return tokio::spawn(async move { opener.replay(id, cwd, dirs, pooled, wanted).await })
                .await
                .map_err(|error| {
                    BridgeError::Unsupported(format!("Antigravity history replay stopped: {error}"))
                })?;
        }

        // Close the previous worker before resuming from Antigravity's saved conversation.
        let previous = lock(&host.inner.state)
            .clients
            .values()
            .find(|client| Some(client.generation) == attached)
            .cloned();
        if let Some(previous) = previous {
            previous.client.close_session(thread_id).await?;
            if let Some(session) = lock(&host.inner.state).sessions.get_mut(thread_id) {
                session.attached = None;
            }
        }

        // Azel already holds the history. Resume without replaying it.
        let setup = pooled
            .client
            .resume_session(thread_id, cwd.as_path(), &dirs)
            .await
            .map_err(|error| session_error(thread_id, error))?;
        self.finish(thread_id, pooled, setup, permissions, &wanted)
            .await
    }

    async fn replay(
        &self,
        id: String,
        cwd: AbsolutePathBuf,
        dirs: Vec<PathBuf>,
        pooled: Pooled,
        wanted: AntigravitySettings,
    ) -> Result<Arc<AcpClient>, BridgeError> {
        let permissions = wanted.tool_permissions();
        let mut translator = Translator::new(id.clone(), cwd.clone());
        translator.begin_replay();
        lock(&self.host.inner.state).sessions.insert(
            id.clone(),
            Session {
                permissions,
                additional_dirs: dirs.clone(),
                translator,
                attached: Some(pooled.generation),
                options: Vec::new(),
            },
        );
        let setup = pooled
            .client
            .load_session(&id, cwd.as_path(), &dirs)
            .await
            .map_err(|error| {
                lock(&self.host.inner.state).sessions.remove(&id);
                session_error(&id, error)
            })?;
        self.finish(&id, pooled, setup, permissions, &wanted).await
    }

    async fn finish(
        &self,
        thread_id: &str,
        pooled: Pooled,
        setup: SessionSetup,
        permissions: ToolPermissions,
        wanted: &AntigravitySettings,
    ) -> Result<Arc<AcpClient>, BridgeError> {
        if let Some(session) = lock(&self.host.inner.state).sessions.get_mut(thread_id) {
            if session.translator.is_replaying() {
                session.translator.end_replay();
            }
            session.permissions = permissions;
            session.attached = Some(pooled.generation);
            session.options = setup.config_options;
        }
        self.host
            .apply_settings(&pooled.client, thread_id, wanted)
            .await?;
        Ok(pooled.client)
    }
}

fn session_error(thread_id: &str, error: AntigravityError) -> BridgeError {
    match error.rpc().map(azel_antigravity::RpcError::kind) {
        Some(RpcErrorKind::UnknownSession) => BridgeError::UnknownSession(thread_id.to_string()),
        _ => error.into(),
    }
}
