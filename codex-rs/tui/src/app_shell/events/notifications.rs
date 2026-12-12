//! Applies app-server notifications to the shell's session state.

use crate::app_shell::ShellState;
use crate::app_shell::agent_activity::AgentChildEvent;
use crate::app_shell::agent_activity::AgentItemPhase;
use crate::app_shell::session_lifecycle::RemoteThreadLifecycle;
use crate::token_usage::TokenUsage;
use base64::Engine;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::SessionSource;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::ThreadTokenUsage;
use codex_app_server_protocol::TokenUsageBreakdown;
use codex_app_server_protocol::TurnStatus;
use codex_protocol::protocol::SubAgentSource;

impl ShellState {
    pub(in crate::app_shell) fn handle_notification(&mut self, notification: ServerNotification) {
        if self.recap.forward(&notification) || self.automatic_title.forward(&notification) {
            return;
        }
        self.handle_voice_notification(&notification);
        match notification {
            ServerNotification::AgentMessageDelta(delta) => {
                if delta.thread_id == self.thread_id.to_string() {
                    self.mark_retry_recovered(&delta.turn_id);
                    self.clear_safety_buffering_for_streaming(&delta.turn_id);
                    if self.push_streaming_assistant_delta(&delta.item_id, &delta.delta) {
                        self.graphics.get_mut().stream_delta(&delta.delta);
                        self.record_streamed_output(&delta.turn_id, &delta.delta);
                    }
                } else if self.prepare_active_agent_thread(&delta.thread_id) {
                    self.agent_activity.record_child_progress(
                        &delta.thread_id,
                        &delta.item_id,
                        AgentChildEvent::Message,
                        &delta.delta,
                    );
                    self.agent_activity.mark_live_thread(&delta.thread_id);
                }
            }
            ServerNotification::PlanDelta(delta) => {
                if delta.thread_id == self.thread_id.to_string() {
                    self.mark_retry_recovered(&delta.turn_id);
                    self.clear_safety_buffering_for_streaming(&delta.turn_id);
                    self.record_streamed_output(&delta.turn_id, &delta.delta);
                }
            }
            ServerNotification::ReasoningSummaryTextDelta(delta) => {
                if delta.thread_id == self.thread_id.to_string() {
                    self.clear_safety_buffering_for_streaming(&delta.turn_id);
                    self.status = "reasoning".to_string();
                } else if self.prepare_active_agent_thread(&delta.thread_id) {
                    self.agent_activity.record_child_progress(
                        &delta.thread_id,
                        &delta.item_id,
                        AgentChildEvent::Reasoning,
                        &delta.delta,
                    );
                    self.agent_activity.mark_live_thread(&delta.thread_id);
                }
            }
            ServerNotification::ReasoningTextDelta(delta) => {
                if delta.thread_id == self.thread_id.to_string() {
                    self.clear_safety_buffering_for_streaming(&delta.turn_id);
                    self.status = "reasoning".to_string();
                    self.record_streamed_output(&delta.turn_id, &delta.delta);
                }
            }
            ServerNotification::TurnStarted(started) => {
                if started.thread_id == self.thread_id.to_string() {
                    self.mark_thread_revert_hydration_stale();
                    self.record_active_turn_started(started.turn.id.clone());
                    self.output_rate.observe_turn_start();
                    self.reset_safety_buffering_for_turn_start(&started.turn.id);
                    self.status = "thinking".to_string();
                } else if self.prepare_active_agent_thread(&started.thread_id) {
                    self.agent_activity.record_child_turn(
                        &started.thread_id,
                        &started.turn.id,
                        &started.turn.status,
                    );
                    self.agent_activity.mark_live_thread(&started.thread_id);
                }
            }
            ServerNotification::TurnCompleted(completed) => {
                if completed.thread_id == self.thread_id.to_string() {
                    self.automatic_recap
                        .note_turn_finished(&completed.turn.status, std::time::Instant::now());
                    self.mark_thread_revert_hydration_stale();
                    let completed_active_turn =
                        self.active_turn_id.as_deref() == Some(completed.turn.id.as_str());
                    let turn_ended = !matches!(&completed.turn.status, TurnStatus::InProgress);
                    if turn_ended {
                        self.last_finished_turn = Some(completed.turn.id.clone());
                    }
                    self.finish_streaming_assistant();
                    self.clear_safety_buffering_for_turn_completion(&completed.turn.id);

                    self.mark_workspace_status_refresh_due();
                    self.status = match completed.turn.status {
                        TurnStatus::Completed => "ready".to_string(),
                        TurnStatus::Failed => "failed".to_string(),
                        TurnStatus::Interrupted => "interrupted".to_string(),
                        TurnStatus::InProgress => "thinking".to_string(),
                    };
                    if completed_active_turn && turn_ended {
                        self.finish_pending_tool_calls(&completed.turn.status);
                        let duration = crate::app_shell::turn_summary::turn_duration(
                            completed.turn.duration_ms,
                            completed.turn.started_at,
                            completed.turn.completed_at,
                        )
                        .or_else(|| self.turn_started_at.map(|started| started.elapsed()));
                        let model_time =
                            self.turn_outputs
                                .get(&completed.turn.id)
                                .and_then(|output| {
                                    self.output_rate
                                        .model_time(std::time::Instant::now(), *output)
                                });
                        self.push_turn_separator(
                            &completed.turn.id,
                            &completed.turn.status,
                            duration,
                            model_time,
                        );
                        self.clear_active_turn();
                        self.request_thread_usage_refresh();
                    }
                } else if self.prepare_active_agent_thread(&completed.thread_id) {
                    self.agent_activity.record_child_turn(
                        &completed.thread_id,
                        &completed.turn.id,
                        &completed.turn.status,
                    );
                    self.agent_activity.mark_live_thread(&completed.thread_id);
                }
            }
            ServerNotification::TurnModelActivity(update) => {
                if update.thread_id == self.thread_id.to_string()
                    && self.active_turn_id.as_deref() == Some(&update.turn_id)
                {
                    use codex_app_server_protocol::TurnModelActivity;
                    let now = std::time::Instant::now();
                    match update.activity {
                        TurnModelActivity::Generating => self.output_rate.begin_request(now),
                        TurnModelActivity::WaitingForTool => self.output_rate.end_request(now),
                        TurnModelActivity::ToolInput { estimated_tokens } => {
                            self.output_rate.add_tokens(now, estimated_tokens)
                        }
                        TurnModelActivity::Usage { output_tokens } => {
                            if self.harness() == crate::harness::Harness::ClaudeCode {
                                // Claude reports cumulative usage of this message. Its end-of-turn
                                // context update can describe only the last partial assistant block.
                                self.output_rate.record_message_usage(now, output_tokens);
                                self.turn_outputs
                                    .insert(update.turn_id, self.output_rate.message_output());
                            } else {
                                self.turn_outputs.insert(update.turn_id, output_tokens);
                            }
                        }
                    }
                }
            }
            ServerNotification::ThreadTokenUsageUpdated(usage) => {
                if usage.thread_id == self.thread_id.to_string() {
                    // Rate-limit and hydration events can replay the same usage.
                    if self.active_turn_id.as_deref() == Some(&usage.turn_id)
                        && self.harness() == crate::harness::Harness::Codex
                        && usage.token_usage.total.output_tokens > self.token_usage.output_tokens
                        && usage.token_usage.last.output_tokens > 0
                    {
                        self.output_rate.record_usage(
                            std::time::Instant::now(),
                            usage.token_usage.last.output_tokens,
                        );
                    }
                    self.apply_token_usage(usage.token_usage);
                }
            }
            ServerNotification::ThreadStatusChanged(changed) => {
                if changed.thread_id == self.thread_id.to_string() {
                    self.mark_thread_revert_hydration_stale();
                }
                self.handle_remote_thread_status(&changed.thread_id, changed.status);
            }
            ServerNotification::ThreadStarted(started) => {
                let thread = started.thread;
                if thread.id == self.thread_id.to_string() {
                    self.ephemeral = thread.ephemeral;
                    self.can_accept_direct_input = thread.can_accept_direct_input != Some(false);
                    self.daybreak_enabled = thread.daybreak_enabled.unwrap_or(false);
                }
                if thread.session_id == self.thread_id.to_string()
                    && matches!(
                        &thread.source,
                        SessionSource::SubAgent(SubAgentSource::ThreadSpawn { .. })
                    )
                {
                    self.mark_active_agent_thread(&thread.id);
                    self.agent_activity.hydrate_threads(vec![thread]);
                }
            }
            ServerNotification::ThreadArchived(archived) => self.handle_remote_thread_lifecycle(
                &archived.thread_id,
                RemoteThreadLifecycle::Archived,
            ),
            ServerNotification::ThreadDeleted(deleted) => self
                .handle_remote_thread_lifecycle(&deleted.thread_id, RemoteThreadLifecycle::Deleted),
            ServerNotification::ThreadUnarchived(unarchived) => self
                .handle_remote_thread_lifecycle(
                    &unarchived.thread_id,
                    RemoteThreadLifecycle::Unarchived,
                ),
            ServerNotification::ThreadClosed(closed) => self
                .handle_remote_thread_lifecycle(&closed.thread_id, RemoteThreadLifecycle::Closed),
            ServerNotification::ThreadProjectUpdated(_) => {}
            ServerNotification::ThreadNameUpdated(updated) => {
                if updated.thread_id == self.thread_id.to_string() {
                    self.mark_thread_revert_hydration_stale();
                    self.automatic_title.cancel();
                    self.thread_name = updated.thread_name;
                }
            }
            ServerNotification::ThreadSettingsUpdated(updated) => {
                if updated.thread_id == self.thread_id.to_string() {
                    self.mark_thread_revert_hydration_stale();
                    let settings = updated.thread_settings;
                    let profile = codex_utils_path_uri::PathUri::try_from(settings.cwd.clone())
                        .map_err(std::io::Error::other)
                        .and_then(|cwd| settings.sandbox_policy.permission_profile_for_cwd(&cwd));
                    match profile {
                        Ok(profile) => self.permission_profile = profile,
                        Err(error) => {
                            self.show_hint(format!("Could not read session permissions: {error}"));
                            return;
                        }
                    }
                    self.active_permission_profile =
                        settings.active_permission_profile.map(Into::into);
                    self.model = settings.model;
                    if std::path::Path::new(&self.cwd) != settings.cwd.as_path() {
                        self.reset_workspace_git_status();
                    }
                    self.cwd = settings.cwd.to_string();
                    self.diff_store.set_display_root(settings.cwd.as_path());
                    self.refresh_open_diff_view();
                    self.mark_workspace_status_refresh_due();
                    self.approval_policy = settings.approval_policy;
                    self.approvals_reviewer =
                        approvals_reviewer_from_api(settings.approvals_reviewer);
                    self.reasoning_effort = settings.effort;
                    self.service_tier = settings.service_tier;
                    self.collaboration_mode = Some(Box::new(settings.collaboration_mode));
                    self.personality = settings.personality;
                } else if self.prepare_active_agent_thread(&updated.thread_id) {
                    self.agent_activity
                        .record_child_settings(&updated.thread_id, &updated.thread_settings);
                }
            }
            ServerNotification::TurnDiffUpdated(updated) => {
                if updated.thread_id == self.thread_id.to_string() {
                    self.mark_thread_revert_hydration_stale();
                    self.record_turn_diff(&updated.turn_id, &updated.diff);
                    self.mark_workspace_status_refresh_due();
                } else if self.is_active_agent_thread(&updated.thread_id) {
                    self.diff_store.mark_history_truncated();
                    self.refresh_open_diff_view();
                    self.mark_workspace_status_refresh_due();
                }
            }
            ServerNotification::TurnPlanUpdated(updated) => {
                if updated.thread_id == self.thread_id.to_string() {
                    self.mark_thread_revert_hydration_stale();
                    self.plan_explanation = updated.explanation;
                    self.plan_steps = updated.plan;
                }
            }
            ServerNotification::ThreadGoalUpdated(updated) => {
                if updated.thread_id == self.thread_id.to_string() {
                    self.record_active_goal(Some(updated.goal));
                }
            }
            ServerNotification::ThreadGoalCleared(cleared) => {
                if cleared.thread_id == self.thread_id.to_string() {
                    self.record_active_goal(None);
                }
            }
            ServerNotification::ThreadQueueChanged(_) => {}
            ServerNotification::ItemStarted(started) => {
                if started.thread_id == self.thread_id.to_string() {
                    if self.tool_progress_status(started.item.id(), Some(&started.turn_id))
                        != crate::app_shell::ToolBlockStatus::Running
                    {
                        return;
                    }
                    self.mark_thread_revert_hydration_stale();
                    self.mark_retry_recovered(&started.turn_id);
                    if matches!(&started.item.payload, ThreadItemPayload::Reasoning { .. })
                        && self.active_turn_id.as_ref() == Some(&started.turn_id)
                    {
                        self.output_rate.begin_reasoning();
                    }
                    if let ThreadItemPayload::ContextCompaction { id } = &started.item.payload
                        && self.active_turn_id.as_ref() == Some(&started.turn_id)
                    {
                        self.compaction_item_id = Some(id.clone());
                    }
                    self.mark_active_agent_threads(&started.item);
                    self.agent_activity.reduce_started(&started.item);
                    self.mark_agent_item_live(&started.item);
                    if let ThreadItemPayload::FileChange { id, changes, .. } = &started.item.payload
                    {
                        self.push_diff_with_status_for_item(
                            id.clone(),
                            crate::app_shell::file_change_detail(changes),
                            crate::app_shell::ToolBlockStatus::Running,
                        );
                    } else if let Some(title) = item_activity_title(&started.item) {
                        let item_id = started.item.id().to_string();
                        self.record_item_activity(&started.item, title.clone(), "in progress");
                        if !matches!(
                            &started.item.payload,
                            ThreadItemPayload::SubAgentActivity { .. }
                        ) {
                            self.push_tool_with_status_for_item(
                                item_id,
                                title,
                                crate::app_shell::ToolBlockStatus::Running,
                                crate::app_shell::tool_groups::tool_action(&started.item.payload),
                            );
                        }
                    }
                } else if self.prepare_active_agent_thread(&started.thread_id) {
                    self.mark_active_agent_threads(&started.item);
                    self.agent_activity.reduce_started(&started.item);
                    self.agent_activity.record_child_item(
                        &started.thread_id,
                        &started.item,
                        AgentItemPhase::Started,
                    );
                    self.agent_activity.mark_live_thread(&started.thread_id);
                    self.mark_agent_item_live(&started.item);
                }
            }
            ServerNotification::ItemCompleted(completed) => {
                if completed.thread_id == self.thread_id.to_string() {
                    self.mark_thread_revert_hydration_stale();
                    self.mark_retry_recovered(&completed.turn_id);
                    if let ThreadItemPayload::ContextCompaction { id } = &completed.item.payload
                        && self.active_turn_id.as_ref() == Some(&completed.turn_id)
                        && self.compaction_item_id.as_ref() == Some(id)
                    {
                        self.compaction_item_id = None;
                    }
                    self.mark_active_agent_threads(&completed.item);
                    let rewind_anchor = match &completed.item.payload {
                        ThreadItemPayload::UserMessage {
                            client_id: None, ..
                        } => crate::app_shell::rewind::RewindAnchor::for_opening_item(
                            &completed.turn_id,
                            &completed.item,
                        ),
                        ThreadItemPayload::UserMessage {
                            client_id: Some(_), ..
                        }
                        | ThreadItemPayload::HookPrompt { .. }
                        | ThreadItemPayload::FunctionCallOutput { .. }
                        | ThreadItemPayload::AgentMessage { .. }
                        | ThreadItemPayload::Plan { .. }
                        | ThreadItemPayload::Reasoning { .. }
                        | ThreadItemPayload::CommandExecution { .. }
                        | ThreadItemPayload::FileChange { .. }
                        | ThreadItemPayload::McpToolCall { .. }
                        | ThreadItemPayload::DynamicToolCall { .. }
                        | ThreadItemPayload::CollabAgentToolCall { .. }
                        | ThreadItemPayload::WebSearch { .. }
                        | ThreadItemPayload::ImageView { .. }
                        | ThreadItemPayload::Sleep(_)
                        | ThreadItemPayload::ImageGeneration(_)
                        | ThreadItemPayload::SubAgentActivity { .. }
                        | ThreadItemPayload::EnteredReviewMode { .. }
                        | ThreadItemPayload::ExitedReviewMode { .. }
                        | ThreadItemPayload::ContextCompaction { .. } => None,
                    };
                    self.ingest_completed_item_for_turn(
                        &completed.turn_id,
                        completed.item.clone(),
                        crate::app_shell::CompletedItemOrigin::Live,
                        rewind_anchor,
                    );
                    self.mark_agent_item_live(&completed.item);
                } else if self.prepare_active_agent_thread(&completed.thread_id) {
                    let changed_workspace = matches!(
                        &completed.item.payload,
                        ThreadItemPayload::FileChange { .. }
                            | ThreadItemPayload::CommandExecution { .. }
                    );
                    let incomplete_edit_history = matches!(
                        &completed.item.payload,
                        ThreadItemPayload::FileChange { .. }
                    );
                    self.mark_active_agent_threads(&completed.item);
                    self.agent_activity.reduce_completed(&completed.item);
                    self.agent_activity.record_child_item(
                        &completed.thread_id,
                        &completed.item,
                        AgentItemPhase::Completed,
                    );
                    self.agent_activity.mark_live_thread(&completed.thread_id);
                    self.mark_agent_item_live(&completed.item);
                    if incomplete_edit_history {
                        self.diff_store.mark_history_truncated();
                        self.refresh_open_diff_view();
                    }
                    if changed_workspace {
                        self.mark_workspace_status_refresh_due();
                    }
                }
            }
            ServerNotification::CommandExecutionOutputDelta(delta) => {
                if delta.thread_id == self.thread_id.to_string() {
                    self.mark_thread_revert_hydration_stale();
                    let status = self.tool_progress_status(&delta.item_id, Some(&delta.turn_id));
                    self.push_output_delta_with_status_for_item(delta.item_id, delta.delta, status);
                } else if self.prepare_active_agent_thread(&delta.thread_id) {
                    self.agent_activity.record_child_progress(
                        &delta.thread_id,
                        &delta.item_id,
                        AgentChildEvent::Output,
                        &delta.delta,
                    );
                    self.agent_activity.mark_live_thread(&delta.thread_id);
                }
            }
            ServerNotification::FileChangePatchUpdated(updated) => {
                if updated.thread_id == self.thread_id.to_string() {
                    if self.tool_progress_status(&updated.item_id, Some(&updated.turn_id))
                        != crate::app_shell::ToolBlockStatus::Running
                    {
                        return;
                    }
                    self.mark_thread_revert_hydration_stale();
                    self.record_file_changes(
                        &updated.turn_id,
                        &updated.item_id,
                        &updated.changes,
                        codex_app_server_protocol::PatchApplyStatus::InProgress,
                    );
                    self.mark_workspace_status_refresh_due();
                    self.push_diff_with_status_for_item(
                        updated.item_id,
                        crate::app_shell::file_change_detail(&updated.changes),
                        crate::app_shell::ToolBlockStatus::Running,
                    );
                } else if self.prepare_active_agent_thread(&updated.thread_id) {
                    self.diff_store.mark_history_truncated();
                    self.refresh_open_diff_view();
                    self.mark_workspace_status_refresh_due();
                }
            }
            ServerNotification::McpToolCallProgress(progress) => {
                if progress.thread_id == self.thread_id.to_string() {
                    if self.tool_progress_status(&progress.item_id, Some(&progress.turn_id))
                        != crate::app_shell::ToolBlockStatus::Running
                    {
                        return;
                    }
                    let title = format!("mcp progress: {}", progress.message);
                    let transcript = crate::app_shell::compact_multiline(title.clone());
                    self.upsert_tool_activity(
                        progress.item_id.clone(),
                        title,
                        "in progress".to_string(),
                    );
                    if let Some(transcript) = transcript {
                        self.push_tool_with_status_for_item(
                            progress.item_id,
                            transcript,
                            crate::app_shell::ToolBlockStatus::Running,
                            /*tool_action*/ None,
                        );
                    }
                } else if self.prepare_active_agent_thread(&progress.thread_id) {
                    self.agent_activity.record_child_progress(
                        &progress.thread_id,
                        &progress.item_id,
                        AgentChildEvent::Mcp,
                        &progress.message,
                    );
                    self.agent_activity.mark_live_thread(&progress.thread_id);
                }
            }
            ServerNotification::ServerRequestResolved(resolved) => {
                if (resolved.thread_id == self.thread_id.to_string()
                    || self.is_active_agent_thread(&resolved.thread_id)
                    || self.has_interactive_request(&resolved.request_id))
                    && self.remove_interactive_request(&resolved.request_id)
                        == crate::app_shell::InteractiveRequestRemoval::Active
                {
                    self.activate_next_interactive_request();
                }
            }
            ServerNotification::CommandExecOutputDelta(delta) => {
                self.mark_thread_revert_hydration_stale();
                let item_id = format!("command-exec:{}", delta.process_id);
                if let Some(output) = base64::engine::general_purpose::STANDARD
                    .decode(delta.delta_base64)
                    .ok()
                    .and_then(|bytes| String::from_utf8(bytes).ok())
                {
                    let status = self.tool_progress_status(&item_id, /*turn_id*/ None);
                    self.push_output_delta_with_status_for_item(item_id, output, status);
                }
            }
            ServerNotification::Error(error) => {
                if error.thread_id == self.thread_id.to_string() {
                    if !error.will_retry && self.active_turn_id.as_ref() == Some(&error.turn_id) {
                        self.compaction_item_id = None;
                    }
                    if error.will_retry {
                        self.status = "retrying".into();
                        tracing::debug!(message = %error.error.message, "retrying turn");
                    } else if !self.handle_safety_access_error(&error.error.message) {
                        self.status = "error".into();
                        self.push_error(error.error.message);
                    }
                } else if self.prepare_active_agent_thread(&error.thread_id) {
                    self.agent_activity.record_child_error(
                        &error.thread_id,
                        &error.turn_id,
                        &error.error.message,
                        error.will_retry,
                    );
                    self.agent_activity.mark_live_thread(&error.thread_id);
                }
            }
            ServerNotification::Warning(warning) => {
                if warning
                    .thread_id
                    .as_deref()
                    .is_none_or(|thread_id| thread_id == self.thread_id.to_string())
                {
                    self.retain_warning(warning.message);
                }
            }
            ServerNotification::GuardianWarning(warning) => {
                if warning.thread_id == self.thread_id.to_string() {
                    // The structured review carries the verdict on the tool itself.
                    self.warnings.record(&warning.message);
                }
            }
            ServerNotification::ConfigWarning(warning) => {
                let mut details = warning.summary;
                if let Some(path) = warning.path {
                    details.push_str(&format!("\n{path}"));
                }
                if let Some(extra) = warning.details {
                    details.push_str(&format!("\n{extra}"));
                }
                self.retain_warning(details);
            }
            ServerNotification::ModelRerouted(rerouted) => {
                if rerouted.thread_id == self.thread_id.to_string() {
                    self.model = rerouted.to_model;
                }
            }
            ServerNotification::ModelVerification(_)
            | ServerNotification::ThreadSampleTextDelta(_) => {}
            ServerNotification::AccountRateLimitsUpdated(updated) => {
                self.apply_rate_limit_update(updated.rate_limits);
            }
            ServerNotification::AccountLoginCompleted(notification) => {
                self.receive_account_login_completed(notification);
            }
            ServerNotification::ModelSafetyBufferingUpdated(updated) => {
                self.on_model_safety_buffering_updated(updated);
                if self.safety_buffering_modal_lines().is_some() {
                    self.close_agent_views();
                    self.close_tool_output();
                    self.close_diff_view();
                    self.pending_session_delete = None;
                }
            }
            ServerNotification::ItemGuardianApprovalReviewStarted(notification) => {
                if notification.thread_id == self.thread_id.to_string() {
                    self.record_guardian_review(
                        notification.review_id,
                        notification.target_item_id.as_deref(),
                        &notification.action,
                        notification.review,
                    );
                }
            }
            ServerNotification::ItemGuardianApprovalReviewCompleted(notification) => {
                if notification.thread_id == self.thread_id.to_string() {
                    self.record_guardian_completion(notification);
                }
            }
            ServerNotification::HookStarted(notification) => {
                if notification.thread_id == self.thread_id.to_string() {
                    self.record_hook_activity(notification.run);
                }
            }
            ServerNotification::HookCompleted(notification) => {
                if notification.thread_id == self.thread_id.to_string() {
                    self.record_hook_activity(notification.run);
                }
            }
            ServerNotification::AuthRecoveryStarted(recovery)
            | ServerNotification::AuthRecoveryCompleted(recovery) => {
                if recovery.thread_id == self.thread_id.to_string() {
                    self.show_hint(recovery.message);
                }
            }
            ServerNotification::StrictReviewRequired(review) => {
                if review.thread_id == self.thread_id.to_string() {
                    self.show_hint("Waiting for required review".to_string());
                }
            }
            ServerNotification::EnvironmentConnected(_)
            | ServerNotification::ThreadReadStateChanged(_)
            | ServerNotification::ThreadSectionChanged(_)
            | ServerNotification::EnvironmentDisconnected(_)
            | ServerNotification::GatewayOAuthChanged(_)
            | ServerNotification::McpServerEventStream(_)
            | ServerNotification::ProjectChanged(_)
            | ServerNotification::ThreadAttachmentUpdated(_)
            | ServerNotification::ThreadPredictionUpdated(_)
            | ServerNotification::ThreadRealtimeItemCompleted(_)
            | ServerNotification::ThreadRealtimeItemStarted(_)
            | ServerNotification::ThreadRealtimeItemTranscriptDelta(_)
            | ServerNotification::ProcessOutputDelta(_)
            | ServerNotification::ThreadReverted(_)
            | ServerNotification::ProcessExited(_)
            | ServerNotification::FileChangeOutputDelta(_)
            | ServerNotification::SkillsChanged(_)
            | ServerNotification::RawResponseItemCompleted(_)
            | ServerNotification::RawResponseCompleted(_)
            | ServerNotification::TerminalInteraction(_)
            | ServerNotification::McpServerOauthLoginCompleted(_)
            | ServerNotification::McpServerStatusUpdated(_)
            | ServerNotification::AccountUpdated(_)
            | ServerNotification::AppListUpdated(_)
            | ServerNotification::RemoteControlStatusChanged(_)
            | ServerNotification::ExternalAgentConfigImportProgress(_)
            | ServerNotification::ExternalAgentConfigImportCompleted(_)
            | ServerNotification::FsChanged(_)
            | ServerNotification::ReasoningSummaryPartAdded(_)
            | ServerNotification::ContextCompacted(_)
            | ServerNotification::TurnModerationMetadata(_)
            | ServerNotification::DeprecationNotice(_)
            | ServerNotification::ThreadSearchPartial(_)
            | ServerNotification::FuzzyFileSearchSessionUpdated(_)
            | ServerNotification::FuzzyFileSearchSessionCompleted(_)
            | ServerNotification::ThreadRealtimeStarted(_)
            | ServerNotification::ThreadRealtimeItemAdded(_)
            | ServerNotification::ThreadRealtimeTranscriptDelta(_)
            | ServerNotification::ThreadRealtimeTranscriptDone(_)
            | ServerNotification::ThreadRealtimeOutputAudioDelta(_)
            | ServerNotification::ThreadRealtimeSdp(_)
            | ServerNotification::ThreadRealtimeError(_)
            | ServerNotification::ThreadRealtimeClosed(_)
            | ServerNotification::WindowsWorldWritableWarning(_)
            | ServerNotification::WindowsSandboxSetupCompleted(_) => {}
        }
    }

    pub(super) fn mark_retry_recovered(&mut self, turn_id: &str) {
        if self.status == "retrying" && self.active_turn_id.as_deref() == Some(turn_id) {
            self.status = "thinking".to_string();
        }
    }

    pub(super) fn apply_token_usage(&mut self, usage: ThreadTokenUsage) {
        self.token_usage = token_usage_from_breakdown(usage.total);
        self.context_token_usage = token_usage_from_breakdown(usage.last);
        self.model_context_window = usage.model_context_window;
    }
}

pub(super) fn token_usage_from_breakdown(breakdown: TokenUsageBreakdown) -> TokenUsage {
    TokenUsage {
        input_tokens: breakdown.input_tokens,
        cached_input_tokens: breakdown.cached_input_tokens,
        output_tokens: breakdown.output_tokens,
        reasoning_output_tokens: breakdown.reasoning_output_tokens,
        total_tokens: breakdown.total_tokens,
    }
}

pub(in crate::app_shell) fn item_activity_title(
    item: &codex_app_server_protocol::ThreadItem,
) -> Option<String> {
    match &item.payload {
        codex_app_server_protocol::ThreadItemPayload::UserMessage { .. }
        | codex_app_server_protocol::ThreadItemPayload::HookPrompt { .. }
        | codex_app_server_protocol::ThreadItemPayload::FunctionCallOutput { .. }
        | codex_app_server_protocol::ThreadItemPayload::AgentMessage { .. }
        | codex_app_server_protocol::ThreadItemPayload::Plan { .. }
        | codex_app_server_protocol::ThreadItemPayload::Reasoning { .. }
        | codex_app_server_protocol::ThreadItemPayload::FileChange { .. }
        | codex_app_server_protocol::ThreadItemPayload::EnteredReviewMode { .. }
        | codex_app_server_protocol::ThreadItemPayload::ExitedReviewMode { .. }
        | codex_app_server_protocol::ThreadItemPayload::ContextCompaction { .. } => None,
        codex_app_server_protocol::ThreadItemPayload::CommandExecution { command, .. } => {
            Some(crate::app_shell::command_display::summary(command))
        }
        codex_app_server_protocol::ThreadItemPayload::McpToolCall { server, tool, .. } => {
            Some(format!("mcp {server}/{tool}"))
        }
        codex_app_server_protocol::ThreadItemPayload::DynamicToolCall {
            namespace, tool, ..
        } => Some(
            namespace
                .as_ref()
                .map(|namespace| format!("tool {namespace}/{tool}"))
                .unwrap_or_else(|| format!("tool {tool}")),
        ),
        codex_app_server_protocol::ThreadItemPayload::CollabAgentToolCall { tool, .. } => {
            Some(format!("agent {tool:?}"))
        }
        codex_app_server_protocol::ThreadItemPayload::SubAgentActivity {
            kind, agent_path, ..
        } => Some(format!("subagent {kind:?}: {agent_path}")),
        codex_app_server_protocol::ThreadItemPayload::WebSearch(item) => {
            Some(format!("web search: {}", item.query))
        }
        codex_app_server_protocol::ThreadItemPayload::ImageView { path, .. } => {
            Some(format!("view image: {path}"))
        }
        codex_app_server_protocol::ThreadItemPayload::Sleep(item) => {
            let duration_ms = item.duration_ms;
            Some(format!("sleep {duration_ms}ms"))
        }
        codex_app_server_protocol::ThreadItemPayload::ImageGeneration(_) => {
            Some("image generation".to_string())
        }
    }
}

pub(super) fn approvals_reviewer_from_api(
    reviewer: codex_app_server_protocol::ApprovalsReviewer,
) -> codex_protocol::config_types::ApprovalsReviewer {
    match reviewer {
        codex_app_server_protocol::ApprovalsReviewer::User => {
            codex_protocol::config_types::ApprovalsReviewer::User
        }
        codex_app_server_protocol::ApprovalsReviewer::AutoReview => {
            codex_protocol::config_types::ApprovalsReviewer::AutoReview
        }
    }
}
