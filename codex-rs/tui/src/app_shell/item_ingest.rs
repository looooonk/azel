//! Turning thread history, streamed deltas, and completed items into transcript lines and activity.

use super::CompletedItemOrigin;
use super::DiffSummary;
use super::ShellState;
use super::ToolActivity;
use super::ToolBlockStatus;
use super::TranscriptKind;
use super::TranscriptLine;
use super::command_display;
use super::diff_model;
use super::diff_path;
use super::interactive_requests::PendingInteractiveRequest;
use super::next_transcript_render_revision;
use super::question_input;
use super::rewind;
use super::tool_groups;
use super::tool_payload;
use super::turn_summary;
use super::user_input::PendingUserInput;
use codex_app_server_protocol::FileUpdateChange;
use codex_app_server_protocol::PatchApplyStatus;
use codex_app_server_protocol::PatchChangeKind;
use codex_app_server_protocol::ThreadItem;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::Turn;
use codex_app_server_protocol::TurnItemsView;
use codex_app_server_protocol::TurnStatus;
use codex_app_server_protocol::UserInput;
use std::collections::VecDeque;

impl ShellState {
    pub(super) fn ingest_turn_history(&mut self, turns: Vec<Turn>) {
        if turns.is_empty() {
            return;
        }

        for turn in turns {
            let terminal_turn_has_in_progress_file_change = turn.status != TurnStatus::InProgress
                && turn.items.iter().any(|item| {
                    matches!(
                        &item.payload,
                        ThreadItemPayload::FileChange {
                            status: PatchApplyStatus::InProgress,
                            ..
                        }
                    )
                });
            if turn.items_view != TurnItemsView::Full || terminal_turn_has_in_progress_file_change {
                self.diff_store.mark_history_truncated();
            }
            let duration =
                turn_summary::turn_duration(turn.duration_ms, turn.started_at, turn.completed_at);
            let turn_id = turn.id;
            for (item_index, item) in turn.items.into_iter().enumerate() {
                let rewind_anchor = if item_index == 0 {
                    rewind::RewindAnchor::for_opening_item(&turn_id, &item)
                } else {
                    None
                };
                let origin = if turn.status != TurnStatus::InProgress
                    && matches!(
                        &item.payload,
                        ThreadItemPayload::FileChange {
                            status: PatchApplyStatus::InProgress,
                            ..
                        }
                    ) {
                    CompletedItemOrigin::UnconfirmedHistorical
                } else {
                    CompletedItemOrigin::Historical
                };
                self.ingest_completed_item_for_turn(&turn_id, item, origin, rewind_anchor);
            }
            if let Some(error) = turn.error {
                self.push_error(error.message);
            }
            if turn.status != TurnStatus::InProgress {
                self.finish_pending_tool_calls(&turn.status);
                self.push_turn_separator(
                    &turn_id,
                    &turn.status,
                    duration,
                    /*observed_model_time*/ None,
                );
            }
        }
    }

    pub(super) fn finish_streaming_assistant(&mut self) {
        if self.streaming_assistant.trim().is_empty() {
            self.clear_streaming_assistant();
            return;
        }
        let message = std::mem::take(&mut self.streaming_assistant);
        let item_id = self.streaming_assistant_item_id.take();
        self.streaming_assistant_revision = next_transcript_render_revision();
        if let Some(item_id) = item_id {
            self.push_assistant_for_item(item_id, message);
        } else {
            self.push_assistant(message);
        }
    }

    pub(super) fn push_streaming_assistant_delta(&mut self, item_id: &str, delta: &str) -> bool {
        if delta.is_empty() {
            return false;
        }
        if self.transcript.iter().rev().any(|item| {
            item.kind == TranscriptKind::Assistant && item.item_id.as_deref() == Some(item_id)
        }) {
            return false;
        }
        if self
            .streaming_assistant_item_id
            .as_deref()
            .is_some_and(|streaming_item_id| streaming_item_id != item_id)
        {
            self.clear_streaming_assistant();
        }
        self.streaming_assistant_item_id
            .get_or_insert_with(|| item_id.to_string());
        self.streaming_assistant.push_str(delta);
        self.streaming_assistant_revision = next_transcript_render_revision();
        true
    }

    pub(super) fn clear_streaming_assistant(&mut self) {
        if self.streaming_assistant.is_empty() && self.streaming_assistant_item_id.is_none() {
            return;
        }
        self.streaming_assistant.clear();
        self.streaming_assistant_item_id = None;
        self.streaming_assistant_revision = next_transcript_render_revision();
    }

    pub(super) fn ingest_completed_item(&mut self, item: ThreadItem, origin: CompletedItemOrigin) {
        let turn_id = self
            .active_turn_id
            .clone()
            .unwrap_or_else(|| "unscoped".to_string());
        self.ingest_completed_item_for_turn(&turn_id, item, origin, /*rewind_anchor*/ None);
    }

    pub(super) fn ingest_completed_item_for_turn(
        &mut self,
        turn_id: &str,
        item: ThreadItem,
        origin: CompletedItemOrigin,
        rewind_anchor: Option<rewind::RewindAnchor>,
    ) {
        self.agent_activity.reduce_completed(&item);
        let tool_action = tool_groups::tool_action(&item.payload);
        let replayed_start = origin != CompletedItemOrigin::Live && item.completed_at_ms.is_none();
        let status_from_timestamps = if replayed_start && item.started_at_ms.is_some() {
            ToolBlockStatus::Running
        } else {
            ToolBlockStatus::Success
        };
        match item.payload {
            ThreadItemPayload::UserMessage {
                client_id, content, ..
            } => {
                let text = format_user_inputs(&content);
                if !text.is_empty() {
                    let mut line = TranscriptLine::new(TranscriptKind::User, text);
                    let rewind_anchor = rewind_anchor.or_else(|| {
                        client_id.as_deref().and_then(|client_id| {
                            self.transcript
                                .iter()
                                .rev()
                                .find(|existing| {
                                    existing.kind == TranscriptKind::User
                                        && existing.item_id.as_deref() == Some(client_id)
                                })
                                .and_then(|existing| existing.rewind_anchor.clone())
                        })
                    });
                    if let Some(anchor) = rewind_anchor {
                        line = line.rewind_anchor(anchor);
                    }
                    if let Some(client_id) = client_id {
                        self.upsert_line(line.item_id(client_id));
                    } else {
                        self.push_line(line);
                    }
                }
            }
            ThreadItemPayload::AgentMessage {
                id,
                text,
                questions,
                ..
            } => {
                let text = crate::assistant_message::with_questions(&text, questions.as_deref());
                if self.streaming_assistant_item_id.as_deref() == Some(id.as_str())
                    || (self.streaming_assistant_item_id.is_none()
                        && self.streaming_assistant == text)
                {
                    self.clear_streaming_assistant();
                }
                if origin == CompletedItemOrigin::Live
                    && let Some(questions) = questions.filter(|questions| !questions.is_empty())
                    && !self.transcript.iter().rev().any(|line| {
                        line.kind == TranscriptKind::Assistant
                            && line.item_id.as_deref() == Some(id.as_str())
                    })
                {
                    let pending = PendingUserInput::from_async(&id, questions);
                    if self
                        .receive_interactive_request(PendingInteractiveRequest::UserInput(pending))
                        .is_err()
                    {
                        self.push_error("Question queue is full");
                    }
                }
                if !text.is_empty() {
                    self.push_assistant_for_item(id, text);
                }
            }
            ThreadItemPayload::FunctionCallOutput {
                id,
                name,
                namespace,
                output,
            } => {
                let title = namespace
                    .map_or_else(|| name.clone(), |namespace| format!("{namespace}/{name}"));
                self.push_tool_with_status_for_item(
                    id.clone(),
                    title,
                    ToolBlockStatus::Success,
                    tool_action,
                );
                if let Some(text) = tool_payload::function_output(&output) {
                    self.push_output_with_status_for_item(id, text, ToolBlockStatus::Success);
                }
            }
            ThreadItemPayload::CommandExecution {
                id,
                command,
                status,
                aggregated_output,
                exit_code,
                duration_ms,
                ..
            } => {
                let title = command_display::completed_summary(&command, exit_code, duration_ms);
                let tool_status = command_tool_status(&status, exit_code);
                self.upsert_tool_activity(
                    id.clone(),
                    title.clone(),
                    format!("{status:?}").to_lowercase(),
                );
                self.push_tool_with_status_for_item(id.clone(), title, tool_status, tool_action);
                if let Some(output) = aggregated_output.and_then(nonempty_output_text) {
                    self.push_output_with_status_for_item(id, output, tool_status);
                } else {
                    self.update_output_status_for_item(&id, tool_status);
                }
            }
            ThreadItemPayload::FileChange {
                id,
                changes,
                status,
            } => {
                if origin != CompletedItemOrigin::UnconfirmedHistorical {
                    self.record_file_changes(turn_id, &id, &changes, status.clone());
                }
                self.push_diff_with_status_for_item(
                    id,
                    file_change_detail(&changes),
                    tool_status_from_debug(&status),
                );
            }
            ThreadItemPayload::McpToolCall {
                id,
                server,
                tool,
                status,
                error,
                result,
                duration_ms,
                ..
            } => {
                let mut title = format!("mcp {server}/{tool}");
                if let Some(duration_ms) = duration_ms {
                    title.push_str(&format!(" ({duration_ms}ms)"));
                }
                let tool_status = tool_status_from_debug(&status);
                self.upsert_tool_activity(
                    id.clone(),
                    title.clone(),
                    format!("{status:?}").to_lowercase(),
                );
                self.push_tool_with_status_for_item(id.clone(), title, tool_status, tool_action);
                if let Some(output) = result.as_deref().and_then(tool_payload::mcp_output) {
                    self.push_output_with_status_for_item(id.clone(), output, tool_status);
                }
                if let Some(error) = error {
                    self.upsert_line(
                        TranscriptLine::new(
                            TranscriptKind::Error,
                            format!("mcp error: {}", error.message),
                        )
                        .item_id(id),
                    );
                }
            }
            ThreadItemPayload::DynamicToolCall {
                id,
                namespace,
                tool,
                arguments,
                status,
                success,
                content_items,
                duration_ms,
            } => {
                let summary = tool_payload::argument_summary(&tool, &arguments);
                let prefix = namespace
                    .map(|namespace| format!("{namespace}/{tool}"))
                    .unwrap_or(tool);
                let result = success
                    .map(|success| if success { "ok" } else { "failed" })
                    .unwrap_or("pending");
                let mut title = match summary {
                    Some(summary) => format!("tool {prefix} · {summary}: {result}"),
                    None => format!("tool {prefix}: {result}"),
                };
                if let Some(duration_ms) = duration_ms {
                    title.push_str(&format!(" ({duration_ms}ms)"));
                }
                let tool_status = dynamic_tool_status(&status, success);
                self.upsert_tool_activity(
                    id.clone(),
                    title.clone(),
                    format!("{status:?}").to_lowercase(),
                );
                self.push_tool_with_status_for_item(id.clone(), title, tool_status, tool_action);
                if let Some(output) = content_items
                    .as_deref()
                    .and_then(tool_payload::dynamic_output)
                {
                    self.push_output_with_status_for_item(id, output, tool_status);
                }
            }
            ThreadItemPayload::CollabAgentToolCall {
                id,
                tool,
                status,
                receiver_thread_ids,
                ..
            } => {
                let title = format!("agent {tool:?}: {} targets", receiver_thread_ids.len());
                self.upsert_subagent_activity(
                    id.clone(),
                    title.clone(),
                    format!("{status:?}").to_lowercase(),
                );
                self.push_tool_with_status_for_item(
                    id,
                    title,
                    tool_status_from_debug(&status),
                    tool_action,
                );
            }
            ThreadItemPayload::SubAgentActivity {
                id,
                kind,
                agent_path,
                ..
            } => {
                let title = format!("subagent {kind:?}: {agent_path}");
                self.upsert_subagent_activity(id, title, "recorded".to_string());
            }
            ThreadItemPayload::WebSearch(item) => {
                let title = format!("web search: {}", item.query);
                // Legacy search-begin records have neither a query, an action, nor results.
                let status = if replayed_start
                    && item.query.is_empty()
                    && item.action.is_none()
                    && item.results.is_none()
                {
                    ToolBlockStatus::Running
                } else {
                    ToolBlockStatus::Success
                };
                self.upsert_tool_activity(
                    item.id.clone(),
                    title.clone(),
                    item.action
                        .as_ref()
                        .map_or_else(|| "completed".to_string(), |action| format!("{action:?}")),
                );
                self.push_tool_with_status_for_item(item.id.clone(), title, status, tool_action);
                if let Some(output) = item.results.as_deref().and_then(tool_payload::web_results) {
                    self.push_output_with_status_for_item(item.id, output, status);
                }
            }
            ThreadItemPayload::ImageView { id, path } => {
                let title = format!("view image: {path}");
                self.upsert_tool_activity(id.clone(), title.clone(), "completed".to_string());
                self.push_tool_with_status_for_item(id, title, status_from_timestamps, tool_action);
            }
            ThreadItemPayload::Sleep(item) => {
                let codex_app_server_protocol::SleepItem {
                    id, duration_ms, ..
                } = item;
                let title = format!("sleep {duration_ms}ms");
                self.upsert_tool_activity(id.clone(), title.clone(), "completed".to_string());
                self.push_tool_with_status_for_item(id, title, status_from_timestamps, tool_action);
            }
            ThreadItemPayload::ImageGeneration(item) => {
                let host = if self.resume_cwd_runtime.uses_remote_workspace_or_environment {
                    tool_payload::ArtifactHost::Remote
                } else {
                    tool_payload::ArtifactHost::Local
                };
                let output = tool_payload::image_generation(&item, host);
                let title = item
                    .saved_path
                    .map(|path| format!("image generation: {}", path.as_path().display()))
                    .unwrap_or_else(|| "image generation".to_string());
                let tool_status = tool_status_from_str(&item.status);
                self.upsert_tool_activity(item.id.clone(), title.clone(), item.status);
                self.push_tool_with_status_for_item(
                    item.id.clone(),
                    title,
                    tool_status,
                    tool_action,
                );
                if let Some(output) = output {
                    self.push_output_with_status_for_item(item.id, output, tool_status);
                }
            }
            ThreadItemPayload::Plan { .. }
            | ThreadItemPayload::Reasoning { .. }
            | ThreadItemPayload::HookPrompt { .. }
            | ThreadItemPayload::EnteredReviewMode { .. }
            | ThreadItemPayload::ExitedReviewMode { .. }
            | ThreadItemPayload::ContextCompaction { .. } => {}
        }
    }

    pub(super) fn upsert_tool_activity(&mut self, id: String, title: String, status: String) {
        upsert_activity(&mut self.tool_activity, id, title, status);
    }

    pub(super) fn upsert_subagent_activity(&mut self, id: String, title: String, status: String) {
        upsert_activity(&mut self.subagent_activity, id, title, status);
    }

    pub(super) fn record_item_activity(&mut self, item: &ThreadItem, title: String, status: &str) {
        let id = item.id().to_string();
        match &item.payload {
            ThreadItemPayload::CollabAgentToolCall { .. }
            | ThreadItemPayload::SubAgentActivity { .. } => {
                self.upsert_subagent_activity(id, title, status.to_string());
            }
            ThreadItemPayload::FileChange { .. } => {}
            _ => self.upsert_tool_activity(id, title, status.to_string()),
        }
    }
}

pub(super) fn upsert_activity(
    activities: &mut VecDeque<ToolActivity>,
    id: String,
    title: String,
    status: String,
) {
    if let Some(existing) = activities.iter_mut().find(|activity| activity.id == id) {
        existing.title = title;
        existing.status = status;
        return;
    }

    activities.push_back(ToolActivity { id, title, status });
    while activities.len() > 8 {
        activities.pop_front();
    }
}

pub(super) fn format_user_inputs(content: &[UserInput]) -> String {
    content
        .iter()
        .map(|input| match input {
            UserInput::Text {
                text,
                text_elements,
            } => {
                if let Some(path) = super::media_attachment::video_path(text, text_elements) {
                    format!("[Video: {}]", super::media_attachment::file_label(&path))
                } else {
                    question_input::visible_answer(text)
                        .unwrap_or_else(|| crate::ide_context::visible_request(text).to_string())
                }
            }
            UserInput::Image { .. } => "[image]".to_string(),
            UserInput::LocalImage { path, .. } => format!("[image {}]", path.display()),
            UserInput::Audio { .. } => "[audio]".to_string(),
            UserInput::LocalAudio { path } => format!("[audio {}]", path.display()),
            UserInput::Skill { name, path } => format!("[skill {name} {}]", path.display()),
            UserInput::Mention { name, path } => format!("[mention {name} {path}]"),
        })
        .collect::<Vec<_>>()
        .join("\n")
}

pub(super) fn command_tool_status<T: std::fmt::Debug>(
    status: &T,
    exit_code: Option<i32>,
) -> ToolBlockStatus {
    if exit_code.is_some_and(|exit_code| exit_code != 0) {
        return ToolBlockStatus::Fail;
    }
    tool_status_from_debug(status)
}

pub(super) fn dynamic_tool_status<T: std::fmt::Debug>(
    status: &T,
    success: Option<bool>,
) -> ToolBlockStatus {
    match success {
        Some(true) => ToolBlockStatus::Success,
        Some(false) => ToolBlockStatus::Fail,
        None => tool_status_from_debug(status),
    }
}

pub(super) fn tool_status_from_debug<T: std::fmt::Debug>(status: &T) -> ToolBlockStatus {
    tool_status_from_str(&format!("{status:?}"))
}

pub(super) fn tool_status_from_str(status: &str) -> ToolBlockStatus {
    match status.to_ascii_lowercase().as_str() {
        "inprogress" | "in_progress" | "running" | "generating" | "queued" | "pending" => {
            ToolBlockStatus::Running
        }
        "interrupted" | "cancelled" | "canceled" => ToolBlockStatus::Interrupted,
        "failed" | "failure" | "errored" | "error" | "declined" => ToolBlockStatus::Fail,
        "completed" | "success" | "succeeded" | "ok" | "done" => ToolBlockStatus::Success,
        _ => ToolBlockStatus::Unconfirmed,
    }
}

pub(super) fn file_change_summary(changes: &[FileUpdateChange]) -> String {
    let summary = diff_summary_from_changes(changes);
    format!(
        "{} files +{} -{}",
        summary.files, summary.additions, summary.removals
    )
}

pub(super) fn file_change_detail(changes: &[FileUpdateChange]) -> String {
    let mut lines = vec![file_change_summary(changes)];
    for change in changes.iter().take(8) {
        let path = diff_path::bounded_visible_path(&change.path);
        let line = match &change.kind {
            PatchChangeKind::Add => format!("  A {path}"),
            PatchChangeKind::Delete => format!("  D {path}"),
            PatchChangeKind::Update { move_path: None } => format!("  M {path}"),
            PatchChangeKind::Update {
                move_path: Some(move_path),
            } => {
                let move_path = move_path.to_string_lossy();
                let move_path = diff_path::bounded_visible_path(&move_path);
                format!("  R {path} -> {move_path}")
            }
        };
        lines.push(line);
    }
    let hidden = changes.len().saturating_sub(8);
    if hidden > 0 {
        lines.push(format!("  ... {hidden} more"));
    }
    lines.join("\n")
}

pub(super) fn diff_summary_from_changes(changes: &[FileUpdateChange]) -> DiffSummary {
    changes.iter().fold(
        DiffSummary {
            files: changes.len(),
            ..DiffSummary::default()
        },
        |mut summary, change| {
            match &change.kind {
                PatchChangeKind::Add => summary.additions += change.diff.lines().count(),
                PatchChangeKind::Delete => summary.removals += change.diff.lines().count(),
                PatchChangeKind::Update { .. } => {
                    let mut in_hunk = false;
                    for line in change.diff.lines() {
                        if diff_model::is_hunk_header(line) {
                            in_hunk = true;
                        } else if in_hunk && line.starts_with('+') {
                            summary.additions += 1;
                        } else if in_hunk && line.starts_with('-') {
                            summary.removals += 1;
                        }
                    }
                }
            }
            summary
        },
    )
}

pub(super) fn compact_multiline(text: String) -> Option<String> {
    let text = text.trim();
    if text.is_empty() {
        return None;
    }
    const MAX_CHARS: usize = 500;
    if text.chars().count() <= MAX_CHARS {
        return Some(text.to_string());
    }
    let mut compact = text.chars().take(MAX_CHARS).collect::<String>();
    compact.push_str("...");
    Some(compact)
}

pub(super) fn nonempty_output_text(text: String) -> Option<String> {
    if text.trim().is_empty() {
        None
    } else {
        Some(text)
    }
}
