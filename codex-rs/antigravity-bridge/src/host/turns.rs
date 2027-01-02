//! Turns: sending prompts, steering and queueing messages, stopping a turn,
//! and answering Antigravity's permission requests.

use super::AntigravityHost;
use super::BridgeError;
use super::lock;
use super::pool::resolved;
use crate::AntigravitySettings;
use crate::approvals;
use crate::approvals::Answer;
use crate::input::prompt_blocks;
use crate::translate::PendingTurn;
use crate::translate::Send;
use azel_antigravity::AcpClient;
use azel_antigravity::AntigravityError;
use azel_antigravity::PromptFuture;
use azel_antigravity::protocol::ContentBlock;
use azel_antigravity::protocol::PermissionOutcome;
use codex_app_server_protocol::QueuedSubmission;
use codex_app_server_protocol::RequestId;
use codex_app_server_protocol::Turn;
use codex_app_server_protocol::UserInput;
use serde_json::Value;
use std::sync::Arc;

/// What became of a message the user queued.
#[derive(Debug, Clone, PartialEq)]
pub enum QueueOutcome {
    Queued(QueuedSubmission),
    /// No turn was running, so the message started one.
    Started(Box<Turn>),
}

impl AntigravityHost {
    /// Sends a message as a new turn, with `settings` applied first.
    ///
    /// # Errors
    ///
    /// Fails while another turn runs or the history loads, for input
    /// Antigravity cannot take, or when the conversation cannot be opened.
    pub async fn start_turn(
        &self,
        thread_id: &str,
        input: Vec<UserInput>,
        client_id: String,
        settings: AntigravitySettings,
    ) -> Result<Turn, BridgeError> {
        prompt_blocks(&input)?;
        let pending = PendingTurn::new(input, client_id, settings);
        let reserved = self
            .with_ready_session(thread_id, |session| {
                session.translator.reserve_turn(&pending)
            })?
            .ok_or(BridgeError::Busy)?;
        self.deliver(thread_id, &reserved, pending).await
    }

    /// Summarizes a conversation's history with Antigravity's own
    /// `/compact` command, run as a turn.
    ///
    /// # Errors
    ///
    /// Fails when the installed Antigravity does not offer `/compact`, while
    /// another turn runs, or when the conversation cannot be opened.
    pub async fn compact(&self, thread_id: &str) -> Result<Turn, BridgeError> {
        let offered = lock(&self.inner.state)
            .commands
            .iter()
            .any(|command| command.name == "compact");
        if !offered {
            return Err(BridgeError::Unsupported(
                "This Antigravity version does not offer /compact".to_string(),
            ));
        }
        let input = vec![UserInput::Text {
            text: "/compact".to_string(),
            text_elements: Vec::new(),
        }];
        self.start_turn(
            thread_id,
            input,
            uuid::Uuid::new_v4().to_string(),
            AntigravitySettings::default(),
        )
        .await
    }

    /// Adds a message to the running turn. Antigravity takes it once its
    /// current reply ends, since ACP cannot add to a reply in progress.
    /// Returns the turn's ID.
    ///
    /// # Errors
    ///
    /// Fails when no turn is running, while the history loads, or for input
    /// Antigravity cannot take.
    pub fn steer(
        &self,
        thread_id: &str,
        input: Vec<UserInput>,
        client_id: String,
    ) -> Result<String, BridgeError> {
        prompt_blocks(&input)?;
        let pending = PendingTurn::new(input, client_id, AntigravitySettings::default());
        self.with_ready_session(thread_id, |session| session.translator.steer(pending))?
            .map_err(|_| BridgeError::Unsupported("No Antigravity turn is running".to_string()))
    }

    /// Lists a conversation's queued messages, oldest first.
    ///
    /// # Errors
    ///
    /// Fails when the conversation is not open.
    pub fn queue_list(&self, thread_id: &str) -> Result<Vec<QueuedSubmission>, BridgeError> {
        self.with_session(thread_id, |session| {
            session
                .translator
                .queued()
                .map(PendingTurn::submission)
                .collect()
        })
    }

    /// Queues a message, or starts it at once when no turn is running.
    ///
    /// # Errors
    ///
    /// Fails while the history loads, for input Antigravity cannot take, or
    /// when the conversation cannot be opened.
    pub async fn queue_add(
        &self,
        thread_id: &str,
        input: Vec<UserInput>,
        client_id: String,
    ) -> Result<QueueOutcome, BridgeError> {
        prompt_blocks(&input)?;
        let pending = PendingTurn::new(input, client_id, AntigravitySettings::default());
        // Reserving and queueing under one lock, so the running turn cannot
        // end in between and leave the message waiting while idle.
        let reserved = self.with_ready_session(thread_id, |session| {
            session.translator.reserve_turn(&pending).ok_or_else(|| {
                let submission = pending.submission();
                Box::new((submission, session.translator.enqueue(pending.clone())))
            })
        })?;
        match reserved {
            Ok(turn_id) => {
                let turn = self.deliver(thread_id, &turn_id, pending).await?;
                Ok(QueueOutcome::Started(Box::new(turn)))
            }
            Err(queued) => {
                let (submission, event) = *queued;
                self.emit([event]);
                Ok(QueueOutcome::Queued(submission))
            }
        }
    }

    /// Replaces a queued message.
    ///
    /// # Errors
    ///
    /// Fails when the conversation or message is unknown.
    pub fn queue_update(
        &self,
        thread_id: &str,
        submission_id: &str,
        input: Vec<UserInput>,
    ) -> Result<QueuedSubmission, BridgeError> {
        prompt_blocks(&input)?;
        let (submission, event) = self
            .with_session(thread_id, |session| {
                session.translator.update_queued(submission_id, input)
            })?
            .ok_or_else(|| BridgeError::UnknownPrompt(submission_id.to_string()))?;
        self.emit([event]);
        Ok(submission)
    }

    /// Removes a queued message. Returns whether it was still queued.
    ///
    /// # Errors
    ///
    /// Fails when the conversation is not open.
    pub fn queue_delete(&self, thread_id: &str, submission_id: &str) -> Result<bool, BridgeError> {
        let event = self.with_session(thread_id, |session| {
            session.translator.delete_queued(submission_id)
        })?;
        let deleted = event.is_some();
        self.emit(event);
        Ok(deleted)
    }

    /// Reorders queued messages.
    ///
    /// # Errors
    ///
    /// Fails when the conversation is not open.
    pub fn queue_reorder(
        &self,
        thread_id: &str,
        submission_ids: &[String],
    ) -> Result<(), BridgeError> {
        let event = self.with_session(thread_id, |session| {
            session.translator.reorder_queued(submission_ids)
        })?;
        self.emit([event]);
        Ok(())
    }

    /// Starts the oldest queued message now, such as after a failed turn
    /// left messages queued.
    ///
    /// # Errors
    ///
    /// Fails while a turn runs or the history loads, when nothing is queued,
    /// or when the conversation cannot be opened.
    pub async fn queue_start(&self, thread_id: &str) -> Result<Turn, BridgeError> {
        let (pending, turn_id) = self
            .with_ready_session(thread_id, |session| {
                let pending = session.translator.reserve_next_queued()?;
                Some((pending, session.translator.reserved_turn_id()?.to_string()))
            })?
            .ok_or(BridgeError::Busy)?;
        self.deliver(thread_id, &turn_id, pending).await
    }

    /// Stops the running turn. Permission requests still waiting are
    /// answered as cancelled, as ACP requires.
    ///
    /// # Errors
    ///
    /// Fails when the conversation is not open.
    pub async fn interrupt(&self, thread_id: &str) -> Result<(), BridgeError> {
        let (waiting, client) = {
            let mut state = lock(&self.inner.state);
            let session = state
                .sessions
                .get_mut(thread_id)
                .ok_or_else(|| BridgeError::UnknownSession(thread_id.to_string()))?;
            let Some(waiting) = session.translator.mark_interrupted() else {
                return Ok(());
            };
            let attached = session.attached;
            let client = state
                .clients
                .values()
                .find(|pooled| Some(pooled.generation) == attached)
                .map(|pooled| pooled.client.clone());
            let prompts: Vec<_> = state
                .prompts
                .extract_if(|_, prompt| {
                    prompt.thread_id == thread_id && waiting.contains(&prompt.tool_call_id)
                })
                .collect();
            (prompts, client)
        };
        let Some(client) = client else {
            return Ok(());
        };
        client.cancel(thread_id)?;
        for (id, prompt) in waiting {
            if let Err(error) =
                client.respond_permission(&prompt.acp_request_id, &PermissionOutcome::Cancelled)
            {
                tracing::debug!("could not cancel Antigravity's request: {error}");
            }
            self.emit([resolved(thread_id.to_string(), id)]);
        }
        Ok(())
    }

    /// The pending tool invocation if the provider supports one-time decisions.
    pub fn reviewable_tool(&self, request_id: &RequestId) -> Option<(String, Value)> {
        let state = lock(&self.inner.state);
        state.prompts.get(&request_key(request_id))?.review.clone()
    }

    /// Answers a permission request with the interface's response.
    ///
    /// # Errors
    ///
    /// Fails when the request is unknown or the response does not match it.
    pub async fn resolve(&self, request_id: &RequestId, result: Value) -> Result<(), BridgeError> {
        let id = request_key(request_id);
        let prompt = lock(&self.inner.state)
            .prompts
            .get(&id)
            .cloned()
            .ok_or_else(|| BridgeError::UnknownPrompt(id.clone()))?;
        let answer = approvals::answer(&prompt, result)?;
        self.answer(&id, answer).await
    }

    /// Declines a permission request the interface could not show.
    ///
    /// # Errors
    ///
    /// Fails when the request is unknown.
    pub async fn reject(&self, request_id: &RequestId) -> Result<(), BridgeError> {
        let id = request_key(request_id);
        let prompt = lock(&self.inner.state)
            .prompts
            .get(&id)
            .cloned()
            .ok_or_else(|| BridgeError::UnknownPrompt(id.clone()))?;
        self.answer(&id, approvals::rejection(&prompt)).await
    }

    async fn answer(&self, id: &str, answer: Answer) -> Result<(), BridgeError> {
        let (prompt, client, events) = {
            let mut state = lock(&self.inner.state);
            let prompt = state
                .prompts
                .remove(id)
                .ok_or_else(|| BridgeError::UnknownPrompt(id.to_string()))?;
            let session = state.sessions.get_mut(&prompt.thread_id);
            let attached = session.as_ref().and_then(|session| session.attached);
            let events = session
                .map(|session| {
                    session
                        .translator
                        .permission_answered(&prompt.tool_call_id, answer.declined)
                })
                .unwrap_or_default();
            let client = state
                .clients
                .values()
                .find(|pooled| Some(pooled.generation) == attached)
                .map(|pooled| pooled.client.clone());
            (prompt, client, events)
        };
        self.emit(events);
        self.emit([resolved(prompt.thread_id.clone(), id.to_string())]);
        let client = client.ok_or_else(|| BridgeError::UnknownSession(prompt.thread_id.clone()))?;
        client.respond_permission(&prompt.acp_request_id, &answer.outcome)?;
        if answer.cancel_turn {
            self.interrupt(&prompt.thread_id).await?;
        }
        Ok(())
    }

    /// Opens the conversation for a turn reserved for `pending`, applies its
    /// settings, announces it, and sends it. A turn that cannot be sent is
    /// given up and never appears.
    async fn deliver(
        &self,
        thread_id: &str,
        turn_id: &str,
        pending: PendingTurn,
    ) -> Result<Turn, BridgeError> {
        let (client, blocks) = match self.prepare(thread_id, &pending).await {
            Ok(prepared) => prepared,
            Err(error) => {
                let events = self
                    .with_session(thread_id, |session| {
                        session.translator.abandon_turn(turn_id)
                    })
                    .unwrap_or_default();
                self.emit(events);
                return Err(error);
            }
        };
        let (events, turn, sent) = self.with_session(thread_id, |session| {
            // Sent under the session's lock, so a stop that follows reaches
            // Antigravity after the prompt.
            let events = session.translator.announce_turn();
            let sent = client.send_prompt(thread_id, blocks);
            (events, session.translator.current_turn(), sent)
        })?;
        self.emit(events);
        let host = self.clone();
        let id = thread_id.to_string();
        tokio::spawn(async move { host.drive(id, client, sent).await });
        turn.ok_or_else(|| BridgeError::UnknownSession(thread_id.to_string()))
    }

    /// Opens the conversation and applies a pending turn's settings.
    async fn prepare(
        &self,
        thread_id: &str,
        pending: &PendingTurn,
    ) -> Result<(Arc<AcpClient>, Vec<ContentBlock>), BridgeError> {
        let blocks = prompt_blocks(&pending.input)?;
        let cwd = self.with_session(thread_id, |session| session.translator.cwd().clone())?;
        let _opening = self.inner.attach.acquire().await;
        let client = self.attach(thread_id, cwd, &pending.settings).await?;
        if pending.settings != AntigravitySettings::default() {
            lock(&self.inner.store).update_session(thread_id, |record| {
                record.settings = record.settings.merged(&pending.settings);
            })?;
        }
        Ok((client, blocks))
    }

    /// Waits for each prompt of a turn to end, sending what follows: the
    /// user's steering messages, then the queued turns.
    async fn drive(
        &self,
        thread_id: String,
        mut client: Arc<AcpClient>,
        mut sent: Result<PromptFuture, AntigravityError>,
    ) {
        loop {
            let result = match sent {
                Ok(prompt) => prompt.await,
                Err(error) => Err(error),
            };
            // Whatever the prompt spent is in the quota now.
            self.refresh_rate_limits();
            let Ok(translation) = self.with_session(&thread_id, |session| {
                session.translator.prompt_returned(&result)
            }) else {
                return;
            };
            self.emit(translation.events);
            let (blocks, steer) = match translation.send {
                None => return,
                Some(Send::Steer(pending)) => {
                    // The input was checked when the user sent it.
                    let blocks = prompt_blocks(&pending.input).unwrap_or_default();
                    (blocks, Some(pending))
                }
                Some(Send::Queued(pending)) => match self.prepare(&thread_id, &pending).await {
                    Ok((next_client, blocks)) => {
                        client = next_client;
                        (blocks, None)
                    }
                    Err(error) => {
                        let events = self
                            .with_session(&thread_id, |session| {
                                let mut events = session.translator.abandon_reserved();
                                events.extend(session.translator.queue_stalled(&error.to_string()));
                                events
                            })
                            .unwrap_or_default();
                        self.emit(events);
                        return;
                    }
                },
            };
            // As in deliver(), keep the announcement and write under one lock.
            // Follow-up prompts do not need a snapshot of the current turn.
            let next = self.with_session(&thread_id, |session| {
                let events = match steer {
                    Some(pending) => session.translator.announce_message(pending),
                    None => session.translator.announce_turn(),
                };
                (events, client.send_prompt(&thread_id, blocks))
            });
            let Ok((events, next)) = next else {
                return;
            };
            self.emit(events);
            sent = next;
        }
    }

    /// Runs `f` on a session that can take the user's messages. While
    /// `session/load` replays the history, a turn reserved now would be filed
    /// into that history, a steer lost with the replayed turn, and a queued
    /// message left with nothing to start it.
    fn with_ready_session<T>(
        &self,
        thread_id: &str,
        f: impl FnOnce(&mut super::Session) -> T,
    ) -> Result<T, BridgeError> {
        self.with_session(thread_id, |session| {
            if session.translator.is_replaying() {
                return Err(BridgeError::Busy);
            }
            Ok(f(session))
        })?
    }

    fn with_session<T>(
        &self,
        thread_id: &str,
        f: impl FnOnce(&mut super::Session) -> T,
    ) -> Result<T, BridgeError> {
        let mut state = lock(&self.inner.state);
        let session = state
            .sessions
            .get_mut(thread_id)
            .ok_or_else(|| BridgeError::UnknownSession(thread_id.to_string()))?;
        Ok(f(session))
    }
}

fn request_key(request_id: &RequestId) -> String {
    match request_id {
        RequestId::String(id) => id.clone(),
        RequestId::Integer(id) => id.to_string(),
    }
}

#[cfg(test)]
#[path = "turns_tests.rs"]
mod tests;
