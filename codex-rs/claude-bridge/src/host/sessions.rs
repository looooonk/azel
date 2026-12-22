//! Opening, listing, and managing Claude Code sessions.

use super::BridgeError;
use super::ClaudeHost;
use super::ClaudeThread;
use super::live_status;
use crate::Workspace;
use crate::history::AgentThreads;
use crate::live::LiveSession;
use crate::live::Origin;
use crate::live::ThreadSettings;
use crate::live::lock;
use crate::threads;
use crate::threads::SessionChoices;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadStatus;
use codex_app_server_protocol::TurnStatus;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::path::Path;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::Ordering;

enum Boundary<'a> {
    Latest,
    Before(&'a str),
    Through(&'a str),
}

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
        let spare = if self.agent_tools.is_none() {
            self.take_spare(&workspace).await
        } else {
            None
        };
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
    /// Claude Code does keep a record of each subagent a side chat runs.
    /// Closing or deleting the chat, or shutting the host down, removes those
    /// records once the chat's process has exited.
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
            Boundary::Latest,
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
            before_turn_id.map_or(Boundary::Latest, Boundary::Before),
            settings,
            fallback_cwd,
            /*persisted*/ true,
        )
        .await
    }

    /// Copies through the selected reply. Pin even the last reply because
    /// Claude Code creates the copy only when its first prompt is sent.
    ///
    /// # Errors
    ///
    /// Fails if the turn is running or unavailable.
    pub async fn fork_thread_through(
        &self,
        thread_id: &str,
        turn_id: &str,
        settings: ThreadSettings,
        fallback_cwd: AbsolutePathBuf,
    ) -> Result<ClaudeThread, BridgeError> {
        self.fork(
            thread_id,
            Boundary::Through(turn_id),
            settings,
            fallback_cwd,
            /*persisted*/ true,
        )
        .await
    }

    async fn fork(
        &self,
        thread_id: &str,
        boundary: Boundary<'_>,
        settings: ThreadSettings,
        fallback_cwd: AbsolutePathBuf,
        persisted: bool,
    ) -> Result<ClaudeThread, BridgeError> {
        let (parent, replies_before) = self.read_history(thread_id, fallback_cwd).await?;
        let mut turns = parent.turns;
        let at = match boundary {
            Boundary::Latest => None,
            Boundary::Before(id) | Boundary::Through(id) => {
                let index = turns
                    .iter()
                    .position(|turn| turn.id == id)
                    .ok_or_else(|| BridgeError::UnknownSession(id.to_string()))?;
                let keep = if let Boundary::Through(_) = boundary {
                    if turns[index].status == TurnStatus::InProgress {
                        return Err(BridgeError::Busy);
                    }
                    index + 1
                } else {
                    index
                };
                let reply = replies_before.get(keep).cloned().flatten();
                // A prompt stopped before Claude wrote any reply cannot be
                // addressed by --resume-session-at. Never silently include
                // later turns or pick the previous turn's reply instead.
                if keep > 0 && (reply.is_none() || replies_before.get(keep - 1) == Some(&reply)) {
                    return Err(BridgeError::Unavailable(
                        "Claude Code saved no reply at this fork point.".into(),
                    ));
                }
                turns.truncate(keep);
                reply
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
        let origin = match boundary {
            Boundary::Before(_) if at.is_none() => Origin::New,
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
            // Claude Code keeps a copy's files where it keeps its source's.
            let project = parent.thread.path.as_deref().and_then(Path::parent);
            copy.ephemeral(
                turns.clone(),
                project.map(|project| project.join(&id)),
                self.inner.home.clone(),
                thread_id,
            )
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
        thread.preview = parent.thread.preview;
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
        let (thread, _) = self.read_history(thread_id, fallback_cwd).await?;
        Ok(thread)
    }

    /// Reads a session, and for each turn of a stored one the UUID of the
    /// last reply before it, which is where a copy without that turn ends.
    async fn read_history(
        &self,
        thread_id: &str,
        fallback_cwd: AbsolutePathBuf,
    ) -> Result<(ClaudeThread, Vec<Option<String>>), BridgeError> {
        let unstored = |thread| Ok((thread, Vec::new()));
        if let Some((record, cwd)) = self.subagent(thread_id) {
            return unstored(super::agents::subagent_thread(record, cwd));
        }
        if let Some(stored) = self.read_stored_agent(thread_id).await {
            return unstored(stored?);
        }
        // A finished subagent that is no longer kept in memory is read from
        // its transcript, which reading its session's history locates.
        if let Some(owner) = self.released_subagent_owner(thread_id) {
            Box::pin(self.read_thread(&owner, fallback_cwd.clone())).await?;
            if let Some(stored) = self.read_stored_agent(thread_id).await {
                return unstored(stored?);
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
            return unstored(ClaudeThread {
                thread,
                turns: kept.unwrap_or_default(),
            });
        };
        let agents = AgentThreads::new(thread_id, self.live_agent_ids(thread_id));
        let host = self.clone();
        let session = live.clone();
        let (mut thread, history) = tokio::task::spawn_blocking(move || {
            host.inner
                .histories
                .session(&transcript, agents, &fallback_cwd, || {
                    // A turn the session is still running has not ended in
                    // the transcript.
                    let state = lock(&session.as_ref()?.shared);
                    state.translator.running_turn_id().map(str::to_string)
                })
        })
        .await
        .map_err(|error| std::io::Error::other(error.to_string()))??;
        if let Some(live) = &live {
            thread.status = live_status(live);
        }
        thread.model = history.model;
        if let Some(path) = &thread.path {
            let cwd = AbsolutePathBuf::from_absolute_path_checked(thread.cwd.as_path())?;
            self.register_stored_agents(thread_id, path, &cwd, history.agents);
        }
        let thread = ClaudeThread {
            thread,
            turns: history.turns,
        };
        let mut boundaries = history.replies_before;
        boundaries.push(history.last_reply);
        Ok((thread, boundaries))
    }

    /// Renames a session through Claude Code.
    ///
    /// # Errors
    ///
    /// Fails when Claude Code cannot be started or rejects the title.
    pub async fn rename(&self, thread_id: &str, title: String) -> Result<(), BridgeError> {
        // Held until the title is set; a chat that was not open closes again.
        let live = self.borrow(thread_id)?;
        *live.title.lock().await = crate::live::TitleState::Closed;
        self.save_title(&live, title).await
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

#[cfg(test)]
#[path = "sessions_tests.rs"]
mod tests;
