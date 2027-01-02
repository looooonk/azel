use super::*;

impl backend::TurnBackend for RecordingBackend {
    async fn thread_goal_get(
        &mut self,
        thread_id: codex_protocol::ThreadId,
    ) -> color_eyre::Result<ThreadGoalGetResponse> {
        self.push(RecordedBackendCall::GoalGet { thread_id });
        Ok(ThreadGoalGetResponse {
            goal: self.active_goal.lock().expect("goal should lock").clone(),
        })
    }

    fn thread_goal_get_in_background(
        &self,
        thread_id: codex_protocol::ThreadId,
    ) -> impl std::future::Future<Output = color_eyre::Result<ThreadGoalGetResponse>> + Send + 'static
    {
        self.push(RecordedBackendCall::GoalGet { thread_id });
        let goal = self.active_goal.lock().expect("goal should lock").clone();
        async move { Ok(ThreadGoalGetResponse { goal }) }
    }

    async fn thread_goal_set(
        &mut self,
        thread_id: codex_protocol::ThreadId,
        objective: Option<String>,
        status: Option<ThreadGoalStatus>,
        token_budget: Option<Option<i64>>,
    ) -> color_eyre::Result<ThreadGoalSetResponse> {
        self.push(RecordedBackendCall::GoalSet {
            thread_id,
            objective: objective.clone(),
            status,
            token_budget,
        });

        let mut goal = self.active_goal.lock().expect("goal should lock");
        let existing = goal.clone();
        let Some(objective) =
            objective.or_else(|| existing.as_ref().map(|goal| goal.objective.clone()))
        else {
            return Err(color_eyre::eyre::eyre!("no goal is currently set"));
        };
        let status = status
            .or_else(|| existing.as_ref().map(|goal| goal.status))
            .unwrap_or(ThreadGoalStatus::Active);
        let mut updated = test_thread_goal(&thread_id, status, &objective);
        updated.token_budget =
            token_budget.unwrap_or_else(|| existing.as_ref().and_then(|goal| goal.token_budget));
        if let Some(existing) = existing {
            updated.tokens_used = existing.tokens_used;
            updated.time_used_seconds = existing.time_used_seconds;
            updated.created_at = existing.created_at;
        }
        *goal = Some(updated.clone());
        Ok(ThreadGoalSetResponse { goal: updated })
    }

    fn resume_usage_limited_goal_in_background(
        &self,
        thread_id: codex_protocol::ThreadId,
    ) -> impl std::future::Future<Output = color_eyre::Result<ThreadGoalSetResponse>> + Send + 'static
    {
        let mut backend = self.clone();
        async move {
            backend
                .thread_goal_set(
                    thread_id,
                    /*objective*/ None,
                    Some(ThreadGoalStatus::Active),
                    /*token_budget*/ None,
                )
                .await
        }
    }

    async fn thread_goal_clear(
        &mut self,
        thread_id: codex_protocol::ThreadId,
    ) -> color_eyre::Result<ThreadGoalClearResponse> {
        self.push(RecordedBackendCall::GoalClear { thread_id });
        let cleared = self
            .active_goal
            .lock()
            .expect("goal should lock")
            .take()
            .is_some();
        Ok(ThreadGoalClearResponse { cleared })
    }

    async fn turn_start(
        &mut self,
        params: backend::AppShellTurnStart,
    ) -> color_eyre::Result<TurnStartResponse> {
        let prompt = format_user_inputs(&params.items);
        self.push(RecordedBackendCall::TurnStart {
            thread_id: params.thread_id,
            prompt,
            cwd: params.cwd,
            model: params.model,
            effort: params.effort,
            collaboration_mode: params.collaboration_mode,
        });
        if let Some(error) = self
            .turn_start_error
            .lock()
            .expect("turn-start error should lock")
            .take()
        {
            return Err(color_eyre::eyre::eyre!(error));
        }
        if let Some(gate) = self.turn_start_gate.clone() {
            gate.acquire_owned()
                .await
                .expect("turn-start gate should remain open")
                .forget();
        }
        Ok(TurnStartResponse {
            turn: test_turn("turn-submit", TurnStatus::InProgress),
        })
    }

    fn turn_start_in_background(
        &self,
        params: backend::AppShellTurnStart,
    ) -> impl std::future::Future<Output = color_eyre::Result<TurnStartResponse>> + Send + 'static
    {
        let mut backend = self.clone();
        async move { backend.turn_start(params).await }
    }

    fn thread_queue_list_in_background(
        &self,
        thread_id: codex_protocol::ThreadId,
    ) -> impl std::future::Future<
        Output = color_eyre::Result<Vec<codex_app_server_protocol::QueuedSubmission>>,
    > + Send
    + 'static {
        self.push(RecordedBackendCall::QueueList(thread_id));
        let submissions = self
            .queued_submissions
            .lock()
            .expect("queued submissions should lock")
            .get(&thread_id)
            .cloned()
            .unwrap_or_default();
        let gate = self.queue_list_gate.clone();
        async move {
            if let Some(gate) = gate {
                gate.acquire_owned()
                    .await
                    .expect("queue-list gate should remain open")
                    .forget();
            }
            Ok(submissions)
        }
    }

    fn thread_queue_mutate_in_background(
        &self,
        thread_id: codex_protocol::ThreadId,
        rpc: queued_messages::QueueRpc,
    ) -> impl std::future::Future<Output = color_eyre::Result<queued_messages::QueueRpcResponse>>
    + Send
    + 'static {
        let backend = self.clone();
        async move {
            match rpc {
                queued_messages::QueueRpc::Add {
                    input,
                    client_user_message_id,
                } => {
                    backend.push(RecordedBackendCall::QueueAdd {
                        thread_id,
                        prompt: format_user_inputs(&input),
                        client_user_message_id: client_user_message_id.clone(),
                    });
                    if let Some(gate) = backend.queue_add_gate.clone() {
                        gate.acquire_owned()
                            .await
                            .expect("queue-add gate should remain open")
                            .forget();
                    }
                    if let Some(error) = backend
                        .queue_add_precommit_errors
                        .lock()
                        .expect("queue-add precommit errors should lock")
                        .pop_front()
                    {
                        return Err(color_eyre::eyre::eyre!(error));
                    }
                    let submission = {
                        let mut submissions = backend
                            .queued_submissions
                            .lock()
                            .expect("queued submissions should lock");
                        let submissions = submissions.entry(thread_id).or_default();
                        submissions
                            .iter()
                            .find(|submission| {
                                submission.client_user_message_id == client_user_message_id
                            })
                            .cloned()
                            .unwrap_or_else(|| {
                                let submission = codex_app_server_protocol::QueuedSubmission {
                                    responsesapi_client_metadata: None,
                                    id: format!("queued-{client_user_message_id}"),
                                    input,
                                    client_user_message_id,
                                };
                                submissions.push(submission.clone());
                                submission
                            })
                    };
                    if let Some(error) = backend
                        .queue_add_errors
                        .lock()
                        .expect("queue-add errors should lock")
                        .pop_front()
                    {
                        return Err(color_eyre::eyre::eyre!(error));
                    }
                    Ok(queued_messages::QueueRpcResponse::Added(submission))
                }
                queued_messages::QueueRpc::Update {
                    queued_submission_id,
                    input,
                } => {
                    backend.push(RecordedBackendCall::QueueUpdate {
                        thread_id,
                        queued_submission_id: queued_submission_id.clone(),
                        prompt: format_user_inputs(&input),
                    });
                    if let Some(error) = backend
                        .queue_update_errors
                        .lock()
                        .expect("queue-update errors should lock")
                        .pop_front()
                    {
                        return Err(color_eyre::eyre::eyre!(error));
                    }
                    let mut submissions = backend
                        .queued_submissions
                        .lock()
                        .expect("queued submissions should lock");
                    let submissions = submissions.entry(thread_id).or_default();
                    let submission = submissions
                        .iter_mut()
                        .find(|submission| submission.id == queued_submission_id)
                        .expect("queued submission should exist");
                    submission.input = input;
                    Ok(queued_messages::QueueRpcResponse::Updated(
                        submission.clone(),
                    ))
                }
                queued_messages::QueueRpc::Delete {
                    queued_submission_id,
                } => {
                    backend.push(RecordedBackendCall::QueueDelete {
                        thread_id,
                        queued_submission_id: queued_submission_id.clone(),
                    });
                    if let Some(error) = backend
                        .queue_delete_errors
                        .lock()
                        .expect("queue-delete errors should lock")
                        .pop_front()
                    {
                        return Err(color_eyre::eyre::eyre!(error));
                    }
                    let mut submissions = backend
                        .queued_submissions
                        .lock()
                        .expect("queued submissions should lock");
                    let submissions = submissions.entry(thread_id).or_default();
                    let before = submissions.len();
                    submissions.retain(|submission| submission.id != queued_submission_id);
                    Ok(queued_messages::QueueRpcResponse::Deleted(
                        submissions.len() != before,
                    ))
                }
                queued_messages::QueueRpc::Reorder {
                    queued_submission_ids,
                } => {
                    backend.push(RecordedBackendCall::QueueReorder {
                        thread_id,
                        queued_submission_ids: queued_submission_ids.clone(),
                    });
                    let mut submissions = backend
                        .queued_submissions
                        .lock()
                        .expect("queued submissions should lock");
                    let submissions = submissions.entry(thread_id).or_default();
                    submissions.sort_by_key(|submission| {
                        queued_submission_ids
                            .iter()
                            .position(|id| id == &submission.id)
                            .unwrap_or(usize::MAX)
                    });
                    Ok(queued_messages::QueueRpcResponse::Reordered)
                }
                queued_messages::QueueRpc::Start => {
                    backend.push(RecordedBackendCall::QueueStart(thread_id));
                    if let Some(gate) = backend.queue_start_gate.clone() {
                        gate.acquire_owned()
                            .await
                            .expect("queue-start gate should remain open")
                            .forget();
                    }
                    let mut submissions = backend
                        .queued_submissions
                        .lock()
                        .expect("queued submissions should lock");
                    let submissions = submissions.entry(thread_id).or_default();
                    if !submissions.is_empty() {
                        submissions.remove(/*index*/ 0);
                    }
                    Ok(queued_messages::QueueRpcResponse::Started(test_turn(
                        "turn-queued",
                        TurnStatus::InProgress,
                    )))
                }
            }
        }
    }

    fn thread_compact_start_in_background(
        &self,
        thread_id: codex_protocol::ThreadId,
    ) -> impl std::future::Future<Output = color_eyre::Result<()>> + Send + 'static {
        self.push(RecordedBackendCall::Compact(thread_id));
        let backend = self.clone();
        async move {
            if let Some(error) = backend.take_action_error() {
                Err(color_eyre::eyre::eyre!(error))
            } else {
                Ok(())
            }
        }
    }

    async fn turn_interrupt(
        &mut self,
        thread_id: codex_protocol::ThreadId,
        turn_id: String,
    ) -> std::result::Result<(), TypedRequestError> {
        self.push(RecordedBackendCall::Interrupt { thread_id, turn_id });
        Ok(())
    }

    fn turn_steer_in_background(
        &self,
        params: backend::AppShellTurnSteer,
    ) -> impl std::future::Future<Output = color_eyre::Result<TurnSteerResponse>> + Send + 'static
    {
        let mut backend = self.clone();
        async move { Ok(backend.turn_steer(params).await?) }
    }

    async fn turn_steer(
        &mut self,
        params: backend::AppShellTurnSteer,
    ) -> std::result::Result<TurnSteerResponse, TypedRequestError> {
        let prompt = format_user_inputs(&params.items);
        self.push(RecordedBackendCall::TurnSteer {
            thread_id: params.thread_id,
            turn_id: params.turn_id.clone(),
            client_user_message_id: params.client_user_message_id,
            prompt,
        });
        if let Some(error) = self.take_action_error() {
            return Err(TypedRequestError::Transport {
                method: "turn/steer".to_string(),
                source: std::io::Error::other(error),
            });
        }
        Ok(TurnSteerResponse {
            turn_id: params.turn_id,
        })
    }
}
