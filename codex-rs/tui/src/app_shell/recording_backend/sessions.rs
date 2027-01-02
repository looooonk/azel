use super::*;

impl backend::SessionBackend for RecordingBackend {
    async fn start_thread_with_session_start_source(
        &mut self,
        config: &Config,
        session_start_source: Option<ThreadStartSource>,
        model_provider_override: Option<&str>,
        _workspace_roots: Option<&[std::path::PathBuf]>,
    ) -> color_eyre::Result<crate::app_server_session::AppServerStartedThread> {
        self.push(RecordedBackendCall::Start(session_start_source));
        self.start_provider_overrides
            .lock()
            .unwrap()
            .push(model_provider_override.map(str::to_owned));
        self.start_configs
            .lock()
            .expect("start configs should lock")
            .push(config.clone());
        let mut started = started_thread(
            "started",
            test_thread_id("01900000-0000-7000-8000-000000000201"),
            /*forked_from_id*/ None,
        );
        started.session.model_provider_id = model_provider_override
            .unwrap_or(&config.model_provider_id)
            .to_owned();
        Ok(started)
    }

    fn start_new_thread_in_background(
        &mut self,
        config: &Config,
        provider: Option<&str>,
        workspace_roots: Option<&[std::path::PathBuf]>,
    ) -> impl std::future::Future<Output = Result<crate::app_server_session::AppServerStartedThread>>
    + Send
    + 'static {
        let mut backend = self.clone();
        let config = config.clone();
        let provider = provider.map(str::to_owned);
        let workspace_roots = workspace_roots.map(<[_]>::to_vec);
        async move {
            backend
                .start_thread_with_session_start_source(
                    &config,
                    Some(ThreadStartSource::Clear),
                    provider.as_deref(),
                    workspace_roots.as_deref(),
                )
                .await
        }
    }

    async fn resume_thread(
        &mut self,
        _config: Config,
        thread_id: codex_protocol::ThreadId,
    ) -> color_eyre::Result<crate::app_server_session::AppServerStartedThread> {
        self.push(RecordedBackendCall::Resume(thread_id));
        if let Some(err) = self.take_action_error() {
            color_eyre::eyre::bail!(err);
        }
        Ok(started_thread(
            "resumed", thread_id, /*forked_from_id*/ None,
        ))
    }

    fn resume_thread_in_background(
        &self,
        config: Config,
        thread_id: codex_protocol::ThreadId,
    ) -> impl std::future::Future<
        Output = color_eyre::Result<crate::app_server_session::AppServerStartedThread>,
    > + Send
    + 'static {
        let mut backend = self.clone();
        async move { backend.resume_thread(config, thread_id).await }
    }

    fn fork_side_thread_in_background(
        &self,
        _config: Config,
        _thread_id: ThreadId,
    ) -> impl std::future::Future<Output = Result<AppServerStartedThread>> + Send + 'static {
        std::future::ready(Err(color_eyre::eyre::eyre!(
            "side fork fixture unavailable"
        )))
    }

    async fn fork_thread(
        &mut self,
        _config: Config,
        thread_id: codex_protocol::ThreadId,
    ) -> color_eyre::Result<crate::app_server_session::AppServerStartedThread> {
        self.push(RecordedBackendCall::Fork(thread_id));
        Ok(started_thread(
            "forked",
            test_thread_id("01900000-0000-7000-8000-000000000202"),
            Some(thread_id),
        ))
    }

    async fn fork_thread_before_turn(
        &mut self,
        _config: Config,
        thread_id: codex_protocol::ThreadId,
        before_turn_id: String,
        goal_continuation: ForkGoalContinuation,
    ) -> color_eyre::Result<crate::app_server_session::AppServerStartedThread> {
        self.push(RecordedBackendCall::ForkBefore {
            thread_id,
            before_turn_id: before_turn_id.clone(),
            goal_continuation,
        });
        if let Some(error) = self.take_action_error() {
            return Err(color_eyre::eyre::eyre!(error));
        }
        let turns = self
            .threads
            .lock()
            .expect("threads should lock")
            .iter()
            .find(|thread| thread.id == thread_id.to_string())
            .and_then(|thread| {
                thread
                    .turns
                    .iter()
                    .position(|turn| turn.id == before_turn_id)
                    .map(|index| thread.turns[..index].to_vec())
            })
            .ok_or_else(|| color_eyre::eyre::eyre!("before-turn boundary was not found"))?;
        let mut started = started_thread(
            "forked",
            test_thread_id("01900000-0000-7000-8000-000000000202"),
            Some(thread_id),
        );
        started.turns = turns;
        Ok(started)
    }

    fn fork_thread_before_turn_in_background(
        &self,
        config: Config,
        thread_id: codex_protocol::ThreadId,
        before_turn_id: String,
        goal_continuation: ForkGoalContinuation,
    ) -> impl std::future::Future<
        Output = color_eyre::Result<crate::app_server_session::AppServerStartedThread>,
    > + Send
    + 'static {
        let mut backend = self.clone();
        async move {
            backend
                .fork_thread_before_turn(config, thread_id, before_turn_id, goal_continuation)
                .await
        }
    }

    async fn thread_list(
        &mut self,
        params: ThreadListParams,
    ) -> color_eyre::Result<ThreadListResponse> {
        let cursor = params.cursor.clone();
        self.push(RecordedBackendCall::ThreadList {
            current_account_only: params.current_account_only,
            archived: params.archived,
            search_term: params.search_term.clone(),
            cursor: cursor.clone(),
        });
        let limit = params.limit.map_or(usize::MAX, |limit| {
            usize::try_from(limit).unwrap_or(usize::MAX)
        });
        let offset = cursor
            .as_deref()
            .and_then(|cursor| cursor.parse::<usize>().ok())
            .unwrap_or_default();
        let search_term = params.search_term.unwrap_or_default();
        let mut data = {
            let threads = self.threads.lock().expect("threads should lock");
            threads
                .iter()
                .filter(|thread| {
                    let matches_search = search_term.is_empty()
                        || thread
                            .name
                            .as_deref()
                            .is_some_and(|name| name.contains(&search_term))
                        || thread.preview.contains(&search_term);
                    let matches_ancestor =
                        params.ancestor_thread_id.as_ref().is_none_or(|ancestor| {
                            if params.archived == Some(true) {
                                return false;
                            }
                            let mut parent = thread.parent_thread_id.as_deref();
                            for _ in 0..threads.len() {
                                let Some(parent_id) = parent else {
                                    return false;
                                };
                                if parent_id == ancestor {
                                    return true;
                                }
                                parent = threads
                                    .iter()
                                    .find(|candidate| candidate.id == parent_id)
                                    .and_then(|candidate| candidate.parent_thread_id.as_deref());
                            }
                            false
                        });
                    matches_search && matches_ancestor
                })
                .cloned()
                .collect::<Vec<_>>()
        };
        let total = data.len();
        data = data.into_iter().skip(offset).take(limit).collect();
        let next_offset = offset.saturating_add(data.len());
        let next_cursor = (next_offset < total).then(|| next_offset.to_string());
        let response = ThreadListResponse {
            read_states: None,
            data,
            next_cursor,
            backwards_cursor: None,
        };
        if let Some(gate) = self.thread_list_gate.clone() {
            gate.acquire_owned()
                .await
                .expect("session-list gate should remain open")
                .forget();
        }
        Ok(response)
    }

    fn thread_list_in_background(
        &self,
        params: ThreadListParams,
    ) -> impl std::future::Future<Output = color_eyre::Result<ThreadListResponse>> + Send + 'static
    {
        let mut backend = self.clone();
        async move { backend.thread_list(params).await }
    }

    fn agent_trace_in_background(
        &self,
        _root: codex_protocol::ThreadId,
        _previous: std::sync::Arc<agent_trace::Trace>,
    ) -> impl std::future::Future<Output = color_eyre::Result<agent_trace::Trace>> + Send + 'static
    {
        std::future::ready(Ok(agent_trace::Trace::default()))
    }

    fn thread_read_full_in_background(
        &self,
        thread_id: codex_protocol::ThreadId,
    ) -> impl std::future::Future<Output = color_eyre::Result<Thread>> + Send + 'static {
        self.push(RecordedBackendCall::ThreadReadFull(thread_id));
        let thread = self
            .threads
            .lock()
            .expect("threads should lock")
            .iter()
            .find(|thread| thread.id == thread_id.to_string())
            .cloned();
        async move { thread.ok_or_else(|| color_eyre::eyre::eyre!("thread {thread_id} was not found")) }
    }

    fn thread_rehydrate_in_background(
        &self,
        thread_id: codex_protocol::ThreadId,
    ) -> impl std::future::Future<Output = color_eyre::Result<backend::ThreadRehydration>> + Send + 'static
    {
        self.push(RecordedBackendCall::ThreadRehydrate(thread_id));
        let thread = self
            .threads
            .lock()
            .expect("threads should lock")
            .iter()
            .find(|thread| thread.id == thread_id.to_string())
            .cloned();
        let gate = self.thread_rehydrate_gate.clone();
        async move {
            if let Some(gate) = gate {
                gate.acquire_owned()
                    .await
                    .expect("thread rehydrate gate should remain open")
                    .forget();
            }
            let thread = thread
                .ok_or_else(|| color_eyre::eyre::eyre!("thread {thread_id} was not found"))?;
            Ok(backend::ThreadRehydration {
                thread,
                timeline: None,
                agent_history_task: None,
            })
        }
    }

    fn thread_usage_in_background(
        &self,
        thread_id: codex_protocol::ThreadId,
    ) -> impl std::future::Future<Output = color_eyre::Result<Option<ThreadUsage>>> + Send + 'static
    {
        self.push(RecordedBackendCall::ThreadUsage(thread_id));
        let thread_usage = self
            .thread_usage
            .lock()
            .expect("thread usage should lock")
            .clone();
        async move { Ok(thread_usage) }
    }

    async fn thread_archive(
        &mut self,
        thread_id: codex_protocol::ThreadId,
    ) -> color_eyre::Result<()> {
        self.push(RecordedBackendCall::Archive(thread_id));
        Ok(())
    }

    async fn thread_unarchive(
        &mut self,
        thread_id: codex_protocol::ThreadId,
    ) -> color_eyre::Result<Thread> {
        self.push(RecordedBackendCall::Unarchive(thread_id));
        Ok(thread_fixture(
            thread_id,
            Some("unarchived"),
            "unarchived preview",
        ))
    }

    async fn thread_delete(
        &mut self,
        thread_id: codex_protocol::ThreadId,
    ) -> color_eyre::Result<()> {
        self.push(RecordedBackendCall::Delete(thread_id));
        if let Some(error) = self.take_action_error() {
            return Err(color_eyre::eyre::eyre!(error));
        }
        Ok(())
    }

    fn thread_delete_in_background(
        &self,
        thread_id: codex_protocol::ThreadId,
    ) -> impl std::future::Future<Output = color_eyre::Result<()>> + Send + 'static {
        let mut backend = self.clone();
        async move { backend.thread_delete(thread_id).await }
    }

    fn thread_descendant_count_in_background(
        &self,
        thread_id: codex_protocol::ThreadId,
    ) -> impl std::future::Future<Output = color_eyre::Result<usize>> + Send + 'static {
        let mut backend = self.clone();
        async move {
            let mut count = 0;
            for archived in [false, true] {
                let response = backend
                    .thread_list(ThreadListParams {
                        include_attached_threads: false,
                        included_thread_ids: None,
                        current_account_only: false,
                        attached_to_thread_id: None,
                        excluded_thread_ids: None,
                        originators: None,
                        project_id: None,
                        section_id: None,
                        cursor: None,
                        limit: None,
                        sort_key: None,
                        sort_direction: None,
                        model_providers: None,
                        source_kinds: None,
                        archived: Some(archived),
                        cwd: None,
                        use_state_db_only: true,
                        search_term: None,
                        parent_thread_id: None,
                        ancestor_thread_id: Some(thread_id.to_string()),
                    })
                    .await?;
                count += response.data.len();
            }
            Ok(count)
        }
    }

    async fn thread_set_name(
        &mut self,
        thread_id: codex_protocol::ThreadId,
        name: String,
    ) -> color_eyre::Result<()> {
        self.push(RecordedBackendCall::SetName { thread_id, name });
        if let Some(error) = self.take_action_error() {
            return Err(color_eyre::eyre::eyre!(error));
        }
        Ok(())
    }

    fn thread_set_name_in_background(
        &self,
        thread_id: codex_protocol::ThreadId,
        name: String,
    ) -> impl std::future::Future<Output = color_eyre::Result<()>> + Send + 'static {
        let mut backend = self.clone();
        async move { backend.thread_set_name(thread_id, name).await }
    }

    async fn unsubscribe_thread(
        &mut self,
        thread_id: codex_protocol::ThreadId,
    ) -> color_eyre::Result<()> {
        self.push(RecordedBackendCall::Unsubscribe(thread_id));
        Ok(())
    }

    async fn unsubscribe_threads(&self, thread_ids: Vec<codex_protocol::ThreadId>) {
        for thread_id in thread_ids {
            self.push(RecordedBackendCall::Unsubscribe(thread_id));
        }
    }

    fn unsubscribe_threads_in_background(
        &self,
        thread_ids: Vec<codex_protocol::ThreadId>,
    ) -> tokio::task::JoinHandle<()> {
        for thread_id in thread_ids {
            self.push(RecordedBackendCall::Unsubscribe(thread_id));
        }
        tokio::spawn(async {})
    }
}
