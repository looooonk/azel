//! Opening, listing, and managing Claude Code sessions.

use super::BridgeError;
use super::ClaudeHost;
use super::ClaudeThread;
use super::live_status;
use crate::history::turns_from_transcript;
use crate::live::LiveSession;
use crate::live::Origin;
use crate::live::ThreadSettings;
use crate::live::lock;
use crate::threads;
use azel_claude_code::StoredSession;
use azel_claude_code::protocol::ClaudeRequest;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadStatus;
use codex_utils_absolute_path::AbsolutePathBuf;

impl ClaudeHost {
    /// Lists stored sessions, newest first.
    ///
    /// # Errors
    ///
    /// Fails when the Claude Code session store cannot be read.
    pub async fn list_threads(
        &self,
        archived: bool,
        search: Option<String>,
        fallback_cwd: AbsolutePathBuf,
    ) -> Result<Vec<Thread>, BridgeError> {
        let host = self.clone();
        let stored = tokio::task::spawn_blocking(move || host.stored_sessions())
            .await
            .map_err(|error| std::io::Error::other(error.to_string()))??;
        let store = {
            // Another window may have archived or restored sessions.
            let mut store = lock(&self.inner.store);
            store.refresh();
            store.clone()
        };
        let sessions = lock(&self.inner.sessions).clone();
        let mut threads: Vec<Thread> = stored
            .iter()
            // A session with nothing to show for it, such as one that never ran a turn.
            .filter(|session| session.title().is_some())
            .filter(|session| store.is_archived(&session.id) == archived)
            .map(|session| {
                let mut thread = threads::stored_thread(session, &fallback_cwd);
                if let Some(live) = sessions.get(&session.id) {
                    thread.status = live_status(live);
                }
                thread
            })
            .filter(|thread| {
                search
                    .as_deref()
                    .is_none_or(|term| threads::matches_search(thread, term))
            })
            .collect();
        threads.sort_by(|a, b| {
            b.recency_at
                .cmp(&a.recency_at)
                .then_with(|| a.id.cmp(&b.id))
        });
        Ok(threads)
    }

    /// Opens a new session in `cwd`.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code is unavailable.
    pub async fn start_thread(
        &self,
        cwd: AbsolutePathBuf,
        settings: ThreadSettings,
    ) -> Result<ClaudeThread, BridgeError> {
        self.binary().await?;
        let spare = {
            let mut spare = self.inner.spare.lock().await;
            match spare.as_ref() {
                Some((_, spare_cwd, _)) if spare_cwd == &cwd => spare.take(),
                _ => None,
            }
        };
        let id = spare
            .as_ref()
            .map_or_else(|| uuid::Uuid::new_v4().to_string(), |(id, _, _)| id.clone());
        let live = self.register(LiveSession::new(
            id.clone(),
            cwd.clone(),
            Origin::New,
            settings,
            self.inner.events.clone(),
        ));
        match spare {
            Some((_, _, session)) => live.adopt(session, ThreadSettings::default()).await,
            None => {
                // Launch now so the first turn does not wait for Claude Code.
                let host = self.clone();
                let warming = live.clone();
                tokio::spawn(async move {
                    if let Ok(binary) = host.binary().await
                        && let Err(error) = warming.controller(binary).await
                    {
                        tracing::warn!("could not start Claude Code: {error}");
                    }
                });
            }
        }
        let mut thread = threads::new_thread(&id, cwd, crate::translate::now_ms() / 1000);
        thread.status = ThreadStatus::Idle;
        Ok(ClaudeThread {
            thread,
            turns: Vec::new(),
        })
    }

    /// Opens a stored session and reads its history.
    ///
    /// The session continues with the model it last used and the permission
    /// mode the user last chose in it; `settings` supplies the rest. Its
    /// permission mode is ignored, because a mode chosen in another session
    /// must not carry over into this one.
    ///
    /// # Errors
    ///
    /// Fails when the session does not exist or cannot be read.
    pub async fn resume_thread(
        &self,
        thread_id: &str,
        settings: ThreadSettings,
        fallback_cwd: AbsolutePathBuf,
    ) -> Result<ClaudeThread, BridgeError> {
        let mut opened = self.read_thread(thread_id, fallback_cwd).await?;
        let live = lock(&self.inner.sessions).get(thread_id).cloned();
        if opened.thread.status == ThreadStatus::NotLoaded {
            opened.thread.status = ThreadStatus::Idle;
        }
        if live.is_none() {
            // Continue with the model the session last used.
            let model = opened
                .thread
                .model
                .as_deref()
                .map(|model| self.catalog_value(model));
            let settings = ThreadSettings {
                model: model.or(settings.model),
                permission_mode: lock(&self.inner.store).session(thread_id).permission_mode,
                ..settings
            };
            self.register(LiveSession::new(
                thread_id.to_string(),
                AbsolutePathBuf::from_absolute_path_checked(opened.thread.cwd.as_path())?,
                Origin::Stored,
                settings,
                self.inner.events.clone(),
            ));
        }
        Ok(opened)
    }

    /// Copies a session into a new one that continues from the same history.
    ///
    /// # Errors
    ///
    /// Fails when the session does not exist or cannot be read.
    pub async fn fork_thread(
        &self,
        thread_id: &str,
        settings: ThreadSettings,
        fallback_cwd: AbsolutePathBuf,
    ) -> Result<ClaudeThread, BridgeError> {
        self.fork_thread_before(
            thread_id,
            /*before_turn_id*/ None,
            settings,
            fallback_cwd,
        )
        .await
    }

    /// Copies a session up to, but not including, one of its turns.
    ///
    /// The copy starts in its source's permission mode: the current one when
    /// the source is open, otherwise the one the user last chose in it. The
    /// permission mode in `settings` is ignored.
    ///
    /// # Errors
    ///
    /// Fails when the session or turn does not exist or cannot be read.
    pub async fn fork_thread_before(
        &self,
        thread_id: &str,
        before_turn_id: Option<&str>,
        settings: ThreadSettings,
        fallback_cwd: AbsolutePathBuf,
    ) -> Result<ClaudeThread, BridgeError> {
        let parent = self.read_thread(thread_id, fallback_cwd).await?;
        let (turns, at) = match before_turn_id {
            None => (parent.turns, None),
            Some(turn_id) => {
                let index = parent
                    .turns
                    .iter()
                    .position(|turn| turn.id == turn_id)
                    .ok_or_else(|| BridgeError::UnknownSession(turn_id.to_string()))?;
                let at = match &parent.thread.path {
                    Some(path) => last_reply_before(path, turn_id).await?,
                    None => None,
                };
                let mut turns = parent.turns;
                turns.truncate(index);
                (turns, at)
            }
        };
        let id = uuid::Uuid::new_v4().to_string();
        let cwd = AbsolutePathBuf::from_absolute_path_checked(parent.thread.cwd.as_path())?;
        let permission_mode = match self.thread_settings(thread_id) {
            Some(open) => open.permission_mode,
            None => lock(&self.inner.store).session(thread_id).permission_mode,
        };
        if let Some(mode) = permission_mode.clone() {
            lock(&self.inner.store)
                .update_session(&id, |choices| choices.permission_mode = Some(mode))?;
        }
        let settings = ThreadSettings {
            permission_mode,
            ..settings
        };
        // Forking before the first turn copies nothing: it is a new session.
        let origin = match (before_turn_id, &at) {
            (Some(_), None) => Origin::New,
            _ => Origin::ForkOf {
                parent: thread_id.to_string(),
                at,
            },
        };
        self.register(LiveSession::new(
            id.clone(),
            cwd.clone(),
            origin,
            settings,
            self.inner.events.clone(),
        ));
        let mut thread = threads::new_thread(&id, cwd, crate::translate::now_ms() / 1000);
        thread.forked_from_id = Some(thread_id.to_string());
        thread.status = ThreadStatus::Idle;
        thread.name = parent
            .thread
            .name
            .clone()
            .map(|name| format!("{name} (fork)"));
        thread.preview = parent.thread.preview.clone();
        Ok(ClaudeThread { thread, turns })
    }

    /// Reads a session and its history without opening it.
    ///
    /// # Errors
    ///
    /// Fails when the session does not exist or cannot be read.
    pub async fn read_thread(
        &self,
        thread_id: &str,
        fallback_cwd: AbsolutePathBuf,
    ) -> Result<ClaudeThread, BridgeError> {
        if let Some((record, cwd)) = self.subagent(thread_id) {
            return Ok(super::agents::subagent_thread(record, cwd));
        }
        if let Some(stored) = self.read_stored_agent(thread_id).await {
            return stored;
        }
        let live = lock(&self.inner.sessions).get(thread_id).cloned();
        let transcript = self
            .inner
            .home
            .as_ref()
            .and_then(|home| home.transcript_path(thread_id).ok().flatten());
        let Some(transcript) = transcript else {
            // A new session has no transcript until its first turn.
            let live = live.ok_or_else(|| BridgeError::UnknownSession(thread_id.to_string()))?;
            let mut thread = threads::new_thread(
                thread_id,
                live.cwd.clone(),
                crate::translate::now_ms() / 1000,
            );
            thread.status = live_status(&live);
            return Ok(ClaudeThread {
                thread,
                turns: Vec::new(),
            });
        };
        let (session, records) = tokio::task::spawn_blocking(move || {
            Ok::<_, std::io::Error>((
                StoredSession::read(transcript.clone())?,
                azel_claude_code::read_transcript(&transcript)?,
            ))
        })
        .await
        .map_err(|error| std::io::Error::other(error.to_string()))??;
        let mut thread = threads::stored_thread(&session, &fallback_cwd);
        if let Some(live) = &live {
            thread.status = live_status(live);
        }
        thread.model = records.iter().rev().find_map(|record| {
            let message = record.get("message").filter(|_| {
                record.get("type").and_then(serde_json::Value::as_str) == Some("assistant")
            })?;
            let model = message.get("model").and_then(serde_json::Value::as_str)?;
            // Synthetic replies, such as local command output, name no real model.
            (!model.starts_with('<')).then(|| model.to_string())
        });
        let agents = crate::history::AgentThreads::new(thread_id, self.live_agent_ids(thread_id));
        let cwd = AbsolutePathBuf::from_absolute_path_checked(thread.cwd.as_path())?;
        let history =
            turns_from_transcript(&records, &cwd, crate::history::Transcript::Session(&agents));
        if let Some(path) = &thread.path {
            self.register_stored_agents(thread_id, path, &cwd, history.agents);
        }
        Ok(ClaudeThread {
            thread,
            turns: history.turns,
        })
    }

    /// Renames a session through Claude Code.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code cannot be started or rejects the title.
    pub async fn rename(&self, thread_id: &str, title: String) -> Result<(), BridgeError> {
        let live = self.live_or_resume(thread_id)?;
        let controller = live.controller(self.binary().await?).await?;
        controller
            .request(ClaudeRequest::RenameSession { title })
            .await?;
        Ok(())
    }

    /// Archives or restores a session in Azel's own store.
    ///
    /// # Errors
    ///
    /// Fails when Azel's store cannot be written.
    pub fn set_archived(&self, thread_id: &str, archived: bool) -> Result<(), BridgeError> {
        lock(&self.inner.store).set_archived(thread_id, archived)?;
        Ok(())
    }

    /// Deletes a session's transcript after stopping its process.
    ///
    /// # Errors
    ///
    /// Fails when the transcript cannot be removed.
    pub async fn delete(&self, thread_id: &str) -> Result<(), BridgeError> {
        let live = lock(&self.inner.sessions).remove(thread_id);
        if let Some(live) = live {
            live.stop().await;
        }
        // Session IDs are UUIDs; refusing anything else keeps the paths below
        // inside Claude Code's own folders.
        if uuid::Uuid::parse_str(thread_id).is_err() {
            return Err(BridgeError::UnknownSession(thread_id.to_string()));
        }
        if let Some(home) = &self.inner.home {
            if let Some(transcript) = home.transcript_path(thread_id)? {
                threads::delete_transcript(&transcript)?;
            }
            // Claude Code also keeps per-session file backups and environments.
            for folder in ["file-history", "session-env"] {
                threads::delete_folder(&home.root().join(folder).join(thread_id))?;
            }
        }
        lock(&self.inner.store).forget(thread_id)?;
        Ok(())
    }
}

/// The UUID of the last assistant record before the user prompt that started
/// `turn_id`, which is where a copy that drops that turn must end.
async fn last_reply_before(
    transcript: &std::path::Path,
    turn_id: &str,
) -> Result<Option<String>, BridgeError> {
    let transcript = transcript.to_path_buf();
    let records =
        tokio::task::spawn_blocking(move || azel_claude_code::read_transcript(&transcript))
            .await
            .map_err(|error| std::io::Error::other(error.to_string()))??;
    let mut last = None;
    for record in &records {
        let uuid = record.get("uuid").and_then(serde_json::Value::as_str);
        if uuid == Some(turn_id) {
            return Ok(last);
        }
        let sidechain = record
            .get("isSidechain")
            .and_then(serde_json::Value::as_bool)
            == Some(true);
        if !sidechain && record.get("type").and_then(serde_json::Value::as_str) == Some("assistant")
        {
            last = uuid.map(str::to_string);
        }
    }
    Err(BridgeError::UnknownSession(turn_id.to_string()))
}

#[cfg(test)]
#[path = "sessions_tests.rs"]
mod tests;
