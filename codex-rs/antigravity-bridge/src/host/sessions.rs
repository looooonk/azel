//! Starting, listing, opening, and changing conversations.

use super::AntigravityHost;
use super::BridgeError;
use super::Session;
use super::lock;
use super::settings_of;
use crate::AntigravitySettings;
use crate::catalog::AntigravityCatalog;
use crate::threads::AntigravityThread;
use crate::threads::in_directory;
use crate::threads::listed_thread;
use crate::threads::matches_search;
use crate::threads::new_thread;
use crate::translate::Translator;
use crate::translate::now_ms;
use azel_antigravity::AcpClient;
use azel_antigravity::RpcErrorKind;
use codex_app_server_protocol::Thread;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::path::PathBuf;
use std::sync::Arc;

/// Which conversations to list.
#[derive(Debug, Clone, Default)]
pub struct ListFilter {
    /// Only conversations in this working directory.
    pub cwd: Option<AbsolutePathBuf>,
    /// Archived conversations instead of the others.
    pub archived: bool,
    /// Only conversations whose title contains this, ignoring case.
    pub search: Option<String>,
}

impl AntigravityHost {
    /// Starts a conversation with `settings` over the user's defaults.
    ///
    /// # Errors
    ///
    /// Fails when Antigravity cannot start, the user is not signed in, or
    /// it rejects the session.
    pub async fn start_thread(
        &self,
        cwd: AbsolutePathBuf,
        additional_dirs: Vec<PathBuf>,
        settings: AntigravitySettings,
    ) -> Result<AntigravityThread, BridgeError> {
        let wanted = self.default_settings().merged(&settings);
        let permissions = wanted.tool_permissions();
        let pooled = self.client_for(cwd.as_path(), permissions).await?;
        let setup = pooled
            .client
            .new_session(cwd.as_path(), &additional_dirs)
            .await?;
        let id = setup.session_id.clone();
        // A new session shows what Antigravity offers before Azel changes it.
        *lock(&self.inner.catalog) = Some(AntigravityCatalog::from_setup(&self.version(), &setup));
        lock(&self.inner.state).sessions.insert(
            id.clone(),
            Session {
                permissions,
                additional_dirs: additional_dirs.clone(),
                translator: Translator::new(id.clone(), cwd.clone()),
                attached: Some(pooled.generation),
                options: setup.config_options,
            },
        );
        self.apply_settings(&pooled.client, &id, &wanted).await?;
        lock(&self.inner.store).update_session(&id, |record| {
            record.settings = wanted;
            record.additional_dirs = additional_dirs;
        })?;
        Ok(self.opened(&id, cwd, now_ms() / 1000))
    }

    /// Forks a conversation through a finished turn, retaining its workspace and settings.
    ///
    /// # Errors
    ///
    /// Fails if the turn cannot be located or Antigravity cannot open the copy.
    pub async fn fork_thread_through(
        &self,
        thread_id: &str,
        turn_id: &str,
        fallback_cwd: AbsolutePathBuf,
    ) -> Result<AntigravityThread, BridgeError> {
        let _opening = self.inner.attach.acquire().await;
        let client = self
            .attach(thread_id, fallback_cwd, &AntigravitySettings::default())
            .await?;
        let (cwd, dirs, point) = {
            let state = lock(&self.inner.state);
            let session = state
                .sessions
                .get(thread_id)
                .ok_or_else(|| BridgeError::UnknownSession(thread_id.to_string()))?;
            (
                session.translator.cwd().clone(),
                session.additional_dirs.clone(),
                session.translator.fork_point(turn_id)?,
            )
        };
        let settings = self.thread_settings(thread_id).unwrap_or_default();
        let copy = client
            .fork_session(thread_id, cwd.as_path(), &dirs, point.as_deref())
            .await?;
        let id = copy.session_id;
        if id == thread_id || id.is_empty() {
            return Err(BridgeError::Unsupported(
                "Antigravity did not return a new session.".into(),
            ));
        }
        // session/fork attaches without replaying. Load the saved branch to
        // get its own turn and step IDs, including for subsequent forks.
        client.close_session(&id).await?;
        lock(&self.inner.store).update_session(&id, |record| {
            record.settings = settings;
            record.additional_dirs = dirs;
        })?;
        self.attach(&id, cwd.clone(), &AntigravitySettings::default())
            .await?;
        let mut opened = self.opened(&id, cwd, now_ms() / 1000);
        opened.thread.forked_from_id = Some(thread_id.to_string());
        Ok(opened)
    }

    /// Lists Antigravity's conversations, newest first.
    ///
    /// # Errors
    ///
    /// Fails when Antigravity cannot start or will not list them.
    pub async fn list_threads(
        &self,
        filter: &ListFilter,
        spawn_in: &AbsolutePathBuf,
    ) -> Result<Vec<Thread>, BridgeError> {
        let pooled = self.any_client(spawn_in.as_path()).await?;
        let sessions = pooled.client.list_sessions().await?;
        let version = self.version();
        let archived: std::collections::HashSet<String> = {
            let mut store = lock(&self.inner.store);
            store.refresh();
            sessions
                .iter()
                .filter(|info| store.is_archived(&info.session_id))
                .map(|info| info.session_id.clone())
                .collect()
        };
        let mut state = lock(&self.inner.state);
        for info in &sessions {
            state.listed.insert(info.session_id.clone(), info.clone());
        }
        let mut threads: Vec<Thread> = sessions
            .iter()
            // ACP lists every directory's conversations; Azel filters them.
            .filter(|info| {
                filter
                    .cwd
                    .as_ref()
                    .is_none_or(|cwd| in_directory(info, cwd))
            })
            .filter(|info| archived.contains(&info.session_id) == filter.archived)
            .filter_map(|info| listed_thread(info, &version))
            .filter(|thread| {
                filter
                    .search
                    .as_deref()
                    .is_none_or(|term| matches_search(thread, term))
            })
            .map(|mut thread| {
                if let Some(session) = state.sessions.get(&thread.id) {
                    thread.status = session.translator.status();
                }
                thread
            })
            .collect();
        drop(state);
        threads.sort_by_key(|thread| std::cmp::Reverse(thread.updated_at));
        Ok(threads)
    }

    /// Opens a conversation and returns it with its history. Reopening one
    /// Azel already has open returns what Azel holds.
    ///
    /// # Errors
    ///
    /// Fails when Antigravity cannot start or does not have the
    /// conversation.
    pub async fn resume_thread(
        &self,
        thread_id: &str,
        fallback_cwd: AbsolutePathBuf,
    ) -> Result<AntigravityThread, BridgeError> {
        let _opening = self.inner.attach.acquire().await;
        self.attach(thread_id, fallback_cwd, &AntigravitySettings::default())
            .await?;
        let cwd = lock(&self.inner.state)
            .sessions
            .get(thread_id)
            .map(|session| session.translator.cwd().clone())
            .ok_or_else(|| BridgeError::UnknownSession(thread_id.to_string()))?;
        Ok(self.opened(thread_id, cwd, now_ms() / 1000))
    }

    /// Reads a conversation with its history, opening it if needed.
    ///
    /// # Errors
    ///
    /// As for [`AntigravityHost::resume_thread`].
    pub async fn read_thread(
        &self,
        thread_id: &str,
        fallback_cwd: AbsolutePathBuf,
    ) -> Result<AntigravityThread, BridgeError> {
        self.resume_thread(thread_id, fallback_cwd).await
    }

    /// Makes sure a conversation is open in a running process and has the
    /// user's settings, and returns that process. The caller holds the attach
    /// permit until its settings update has been saved.
    pub(super) async fn attach(
        &self,
        thread_id: &str,
        fallback_cwd: AbsolutePathBuf,
        update: &AntigravitySettings,
    ) -> Result<Arc<AcpClient>, BridgeError> {
        let open = lock(&self.inner.state)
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
                let dirs = lock(&self.inner.store)
                    .session(thread_id)
                    .map(|record| record.additional_dirs.clone())
                    .unwrap_or_default();
                let cwd = self
                    .listed_cwd(thread_id, &fallback_cwd)
                    .await
                    .unwrap_or(fallback_cwd);
                (cwd, dirs, None, None)
            }
        };
        let wanted = {
            let store = lock(&self.inner.store);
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
        let pooled = self.client_for(cwd.as_path(), permissions).await?;
        if attached == Some(pooled.generation) {
            if update != &AntigravitySettings::default() {
                self.apply_settings(&pooled.client, thread_id, update)
                    .await?;
            }
            return Ok(pooled.client);
        }
        // Close the previous worker before resuming from Antigravity's saved conversation.
        let previous = lock(&self.inner.state)
            .clients
            .values()
            .find(|client| Some(client.generation) == attached)
            .cloned();
        if let Some(previous) = previous {
            previous.client.close_session(thread_id).await?;
            if let Some(session) = lock(&self.inner.state).sessions.get_mut(thread_id) {
                session.attached = None;
            }
        }
        let setup = if known {
            // Azel holds the history; reopening without a replay keeps it.
            pooled
                .client
                .resume_session(thread_id, cwd.as_path(), &dirs)
                .await
        } else {
            {
                let mut state = lock(&self.inner.state);
                let mut translator = Translator::new(thread_id.to_string(), cwd.clone());
                translator.begin_replay();
                state.sessions.insert(
                    thread_id.to_string(),
                    Session {
                        permissions,
                        additional_dirs: dirs.clone(),
                        translator,
                        attached: Some(pooled.generation),
                        options: Vec::new(),
                    },
                );
            }
            pooled
                .client
                .load_session(thread_id, cwd.as_path(), &dirs)
                .await
        };
        let setup = match setup {
            Ok(setup) => setup,
            Err(error) => {
                if !known {
                    lock(&self.inner.state).sessions.remove(thread_id);
                }
                return Err(match error.rpc().map(azel_antigravity::RpcError::kind) {
                    Some(RpcErrorKind::UnknownSession) => {
                        BridgeError::UnknownSession(thread_id.to_string())
                    }
                    _ => error.into(),
                });
            }
        };
        if let Some(session) = lock(&self.inner.state).sessions.get_mut(thread_id) {
            if !known {
                session.translator.end_replay();
            }
            session.permissions = permissions;
            session.attached = Some(pooled.generation);
            session.options = setup.config_options;
        }
        self.apply_settings(&pooled.client, thread_id, &wanted)
            .await?;
        Ok(pooled.client)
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

    /// Archives or restores a conversation in Azel's lists. Antigravity
    /// keeps the conversation either way.
    ///
    /// # Errors
    ///
    /// Fails when Azel's store cannot be written.
    pub fn set_archived(&self, thread_id: &str, archived: bool) -> Result<(), BridgeError> {
        lock(&self.inner.store).set_archived(thread_id, archived)?;
        Ok(())
    }

    /// Deletes a conversation with Antigravity's own `agy conversations
    /// clean` command.
    ///
    /// # Errors
    ///
    /// Fails while a turn runs, or when the command fails.
    pub async fn delete(&self, thread_id: &str) -> Result<(), BridgeError> {
        if self.is_busy(thread_id) {
            return Err(BridgeError::Busy);
        }
        self.release(thread_id).await;
        let binary = self.binary().await?;
        let output = tokio::process::Command::new(binary.path())
            .args(["conversations", "clean", "--yes", thread_id])
            .stdin(std::process::Stdio::null())
            .output()
            .await?;
        if !output.status.success() {
            let message = String::from_utf8_lossy(&output.stderr).trim().to_string();
            return Err(BridgeError::Unsupported(format!(
                "Antigravity could not delete the conversation: {message}"
            )));
        }
        lock(&self.inner.state).listed.remove(thread_id);
        lock(&self.inner.store).forget(thread_id)?;
        Ok(())
    }

    /// Closes an idle conversation, freeing what Azel and Antigravity hold
    /// for it. Returns `false`, keeping it open, while a turn runs or
    /// messages wait; a conversation that is not open has nothing to free.
    pub async fn release(&self, thread_id: &str) -> bool {
        let _opening = self.inner.attach.acquire().await;
        let pooled = {
            let mut state = lock(&self.inner.state);
            let Some(session) = state.sessions.get(thread_id) else {
                return true;
            };
            if session.translator.is_busy() || session.translator.queued().next().is_some() {
                return false;
            }
            let attached = state
                .sessions
                .remove(thread_id)
                .and_then(|session| session.attached);
            state
                .clients
                .values()
                .find(|pooled| Some(pooled.generation) == attached)
                .cloned()
        };
        if let Some(pooled) = pooled
            && let Err(error) = pooled.client.close_session(thread_id).await
        {
            tracing::debug!("could not close Antigravity session {thread_id}: {error}");
        }
        true
    }

    /// Whether a conversation has a turn running or about to start.
    pub fn is_busy(&self, thread_id: &str) -> bool {
        lock(&self.inner.state)
            .sessions
            .get(thread_id)
            .is_some_and(|session| session.translator.is_busy())
    }

    /// The thread and turns of an open conversation.
    fn opened(&self, thread_id: &str, cwd: AbsolutePathBuf, now: i64) -> AntigravityThread {
        let mut thread = new_thread(thread_id, cwd, now, &self.version());
        let turns = {
            let state = lock(&self.inner.state);
            match state.sessions.get(thread_id) {
                Some(session) => {
                    thread.name = state
                        .listed
                        .get(thread_id)
                        .and_then(|info| info.title.clone());
                    thread.status = session.translator.status();
                    let settings = settings_of(&session.options);
                    thread.model = settings.model;
                    session.translator.turns()
                }
                None => Vec::new(),
            }
        };
        if let Some(first) = turns.first().and_then(|turn| turn.items.first())
            && let codex_app_server_protocol::ThreadItemPayload::UserMessage { content, .. } =
                &first.payload
        {
            thread.preview = content
                .iter()
                .filter_map(|input| match input {
                    codex_app_server_protocol::UserInput::Text { text, .. } => Some(text.as_str()),
                    _ => None,
                })
                .collect::<Vec<_>>()
                .join(" ");
        }
        AntigravityThread { thread, turns }
    }
}

#[cfg(test)]
#[path = "sessions_tests.rs"]
mod tests;
