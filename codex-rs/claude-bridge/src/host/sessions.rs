//! Opening, listing, and managing Claude Code sessions.

use super::BridgeError;
use super::ClaudeHost;
use super::ClaudeThread;
use super::live_status;
use crate::Workspace;
use crate::history::turns_from_transcript;
use crate::live::LiveSession;
use crate::live::Origin;
use crate::live::ThreadSettings;
use crate::live::lock;
use crate::threads;
use crate::threads::SessionChoices;
use azel_claude_code::StoredSession;
use azel_claude_code::protocol::ClaudeRequest;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadStatus;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::Ordering;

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
        self.list_indexed(archived, search, fallback_cwd, false)
            .await
    }

    /// Lists every matching stored session, waiting for the full index.
    /// Use this for an explicit title lookup or a startup choice such as `--last`.
    ///
    /// # Errors
    ///
    /// Fails when the Claude Code session store cannot be read.
    pub async fn list_threads_complete(
        &self,
        archived: bool,
        search: Option<String>,
        fallback_cwd: AbsolutePathBuf,
    ) -> Result<Vec<Thread>, BridgeError> {
        self.list_indexed(archived, search, fallback_cwd, true)
            .await
    }

    /// Changes whenever a stored session summary is added, changed or removed.
    pub fn stored_sessions_revision(&self) -> u64 {
        self.inner.summaries.revision()
    }

    async fn list_indexed(
        &self,
        archived: bool,
        search: Option<String>,
        fallback_cwd: AbsolutePathBuf,
        complete: bool,
    ) -> Result<Vec<Thread>, BridgeError> {
        let stored = self.inner.summaries.sessions(self, complete).await?;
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

    /// Opens a new session in a workspace: a working directory, which is
    /// all an `AbsolutePathBuf` gives, or one with further project roots.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code is unavailable.
    pub async fn start_thread(
        &self,
        workspace: impl Into<Workspace>,
        settings: ThreadSettings,
    ) -> Result<ClaudeThread, BridgeError> {
        let workspace = workspace.into();
        self.binary().await?;
        let spare = self.take_spare(&workspace).await;
        let id = spare
            .as_ref()
            .map_or_else(|| uuid::Uuid::new_v4().to_string(), |(id, _)| id.clone());
        let cwd = workspace.cwd().clone();
        let choices = SessionChoices {
            permission_mode: settings.permission_mode.clone(),
            additional_dirs: paths(workspace.additional_dirs()),
        };
        let live = self.register(
            LiveSession::new(
                id.clone(),
                workspace,
                Origin::New,
                settings,
                self.inner.events.clone(),
            )
            .remembering(choices),
        );
        match spare {
            Some((_, session)) => live.adopt(session, ThreadSettings::default()),
            None => {
                // Launch now so the first turn does not wait for Claude Code.
                let host = self.clone();
                tokio::spawn(async move {
                    if let Err(error) = host.controller(&live).await {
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
    /// The session continues with the model it last used, in the permission
    /// mode the user last chose in it, and with the project roots it was
    /// started with; `settings` supplies the rest. Its permission mode is
    /// ignored, because a mode chosen in another session must not carry over
    /// into this one.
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
        if opened.thread.status == ThreadStatus::NotLoaded {
            opened.thread.status = ThreadStatus::Idle;
        }
        // Continue with the model the session last used.
        let model = opened
            .thread
            .model
            .as_deref()
            .map(|model| self.catalog_value(model));
        let settings = ThreadSettings {
            model: model.or(settings.model),
            ..settings
        };
        let cwd = AbsolutePathBuf::from_absolute_path_checked(opened.thread.cwd.as_path())?;
        let reopened = self.stored_session(thread_id, cwd, settings);
        {
            let mut sessions = lock(&self.inner.sessions);
            match sessions.get(thread_id) {
                Some(live) => {
                    // The user is back before the session finished closing.
                    live.closing.store(false, Ordering::Release);
                    live.notify_idle();
                    // A session opened only to serve a request is now the user's.
                    if lock(&live.borrowed).take().is_some() {
                        let mut desired = lock(&live.desired);
                        let stored = lock(&reopened.desired).clone();
                        let mut promoted = super::merge_settings(stored.clone(), desired.clone());
                        promoted.permission_mode = stored.permission_mode;
                        *desired = promoted;
                    }
                }
                None => {
                    sessions.insert(thread_id.to_string(), Arc::new(reopened));
                }
            }
        }
        self.warn_if_untested();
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

    /// Copies a session into a side chat that leaves nothing behind: Claude
    /// Code stores no transcript of it, so it is never listed and cannot be
    /// resumed once closed. While it is open, [`ClaudeHost::read_thread`]
    /// returns the copied history followed by the side chat's own turns.
    ///
    /// # Errors
    ///
    /// Fails when the session does not exist or cannot be read.
    pub async fn fork_side_thread(
        &self,
        thread_id: &str,
        settings: ThreadSettings,
        fallback_cwd: AbsolutePathBuf,
    ) -> Result<ClaudeThread, BridgeError> {
        self.fork(
            thread_id,
            /*before_turn_id*/ None,
            settings,
            fallback_cwd,
            /*persisted*/ false,
        )
        .await
    }

    /// Copies a session up to, but not including, one of its turns.
    ///
    /// The copy works in its source's directories and starts in its source's
    /// permission mode: the current one when the source is open, otherwise
    /// the one the user last chose in it. The permission mode in `settings`
    /// is ignored.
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
        self.fork(
            thread_id,
            before_turn_id,
            settings,
            fallback_cwd,
            /*persisted*/ true,
        )
        .await
    }

    async fn fork(
        &self,
        thread_id: &str,
        before_turn_id: Option<&str>,
        settings: ThreadSettings,
        fallback_cwd: AbsolutePathBuf,
        persisted: bool,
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
        let (permission_mode, additional_dirs) = match self.live(thread_id) {
            Ok(open) => (
                lock(&open.desired).permission_mode.clone(),
                open.additional_dirs.clone(),
            ),
            Err(_) => {
                let choices = lock(&self.inner.store).session(thread_id);
                (
                    choices.permission_mode,
                    super::absolute_dirs(choices.additional_dirs),
                )
            }
        };
        let choices = SessionChoices {
            permission_mode: permission_mode.clone(),
            additional_dirs: paths(&additional_dirs),
        };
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
        let copy = LiveSession::new(
            id.clone(),
            Workspace::new(cwd.clone()).with_additional_dirs(additional_dirs),
            origin,
            settings,
            self.inner.events.clone(),
        );
        self.register(if persisted {
            copy.remembering(choices)
        } else {
            copy.ephemeral(turns.clone())
        });
        let mut thread = threads::new_thread(&id, cwd, crate::translate::now_ms() / 1000);
        thread.forked_from_id = Some(thread_id.to_string());
        thread.ephemeral = !persisted;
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
        // A finished subagent that is no longer kept in memory is read from
        // its transcript, which reading its session's history locates.
        if let Some(owner) = self.released_subagent_owner(thread_id) {
            Box::pin(self.read_thread(&owner, fallback_cwd.clone())).await?;
            if let Some(stored) = self.read_stored_agent(thread_id).await {
                return stored;
            }
        }
        let live = lock(&self.inner.sessions).get(thread_id).cloned();
        let Some(transcript) = self.transcript(thread_id) else {
            // A new session has no transcript until its first turn, and a
            // side chat never has one: Azel keeps its turns itself.
            let live = live.ok_or_else(|| BridgeError::UnknownSession(thread_id.to_string()))?;
            let mut thread = threads::new_thread(
                thread_id,
                live.cwd.clone(),
                crate::translate::now_ms() / 1000,
            );
            thread.status = live_status(&live);
            thread.ephemeral = !live.persisted;
            let kept = lock(&live.shared).translator.history().map(<[_]>::to_vec);
            return Ok(ClaudeThread {
                thread,
                turns: kept.unwrap_or_default(),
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
        // Held until the title is set; a chat that was not open closes again.
        let live = self.borrow(thread_id)?;
        let controller = self.controller(&live).await?;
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

    /// Deletes a session's transcript once its process has exited.
    ///
    /// # Errors
    ///
    /// Fails when the transcript cannot be removed.
    pub async fn delete(&self, thread_id: &str) -> Result<(), BridgeError> {
        let live = lock(&self.inner.sessions).remove(thread_id);
        if let Some(process) = live.and_then(|live| live.stop()) {
            // An exiting process may still write the files removed below.
            let _ = process.await;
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

fn paths(dirs: &[AbsolutePathBuf]) -> Vec<PathBuf> {
    dirs.iter().map(AbsolutePathBuf::to_path_buf).collect()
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
