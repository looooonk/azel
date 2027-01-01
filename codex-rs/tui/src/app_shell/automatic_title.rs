//! Only a successful first submission to an explicitly new thread can start a title.
//! The worker stays with its session when the user switches to another conversation.
use super::ShellState;
use super::backend::AppShellBackend;
use super::backend_background::set_thread_name;
use super::workspace_requests::workspace_request_id;
use crate::harness::Harness;
use crate::temporary_structured_request::TemporaryStructuredThreadOptions;
use crate::temporary_structured_request::run_temporary_structured_turn;
use crate::temporary_structured_request::start_temporary_thread;
use azel_titles::MAX_ATTEMPTS;
use azel_titles::TitlePrompt;
use codex_app_server_client::AppServerRequestHandle;
use codex_app_server_protocol::ClientRequest;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ThreadReadParams;
use codex_app_server_protocol::ThreadReadResponse;
use codex_app_server_protocol::ThreadSetNameParams;
use codex_app_server_protocol::ThreadSource;
use codex_protocol::ThreadId;
use codex_protocol::openai_models::ReasoningEffort;
use color_eyre::Result;
use serde_json::json;
use std::sync::Arc;
use std::sync::OnceLock;
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

#[derive(Default)]
pub(super) struct AutomaticTitle {
    eligible: bool,
    // Keep both subscriptions identifiable so late notifications from a
    // rejected attempt can never reach the retry or a visible conversation.
    attempts: Arc<[OnceLock<TitleTurn>; MAX_ATTEMPTS]>,
    cancellation: CancellationToken,
}

struct TitleTurn {
    id: String,
    sender: mpsc::UnboundedSender<ServerNotification>,
}

impl Drop for AutomaticTitle {
    fn drop(&mut self) {
        self.cancellation.cancel();
    }
}

impl AutomaticTitle {
    pub(super) fn new(eligible: bool) -> Self {
        Self {
            eligible,
            attempts: Arc::default(),
            cancellation: CancellationToken::new(),
        }
    }

    pub(super) fn cancel(&mut self) {
        self.eligible = false;
        self.cancellation.cancel();
    }

    pub(super) fn owns_thread(&self, id: &str) -> bool {
        self.attempt(id).is_some()
    }

    fn attempt(&self, id: &str) -> Option<&TitleTurn> {
        self.attempts
            .iter()
            .filter_map(OnceLock::get)
            .find(|turn| turn.id == id)
    }

    pub(super) fn forward(&self, event: &ServerNotification) -> bool {
        let thread = match event {
            ServerNotification::ItemCompleted(item) => &item.thread_id,
            ServerNotification::TurnCompleted(turn) => &turn.thread_id,
            _ => return false,
        };
        let Some(attempt) = self.attempt(thread) else {
            return false;
        };
        let _ = attempt.sender.send(event.clone());
        true
    }
}

impl ShellState {
    pub(super) fn cancel_title(&mut self, id: ThreadId) {
        if self.thread_id == id {
            self.automatic_title.cancel();
        } else if let Some(chat) = self.hidden_sessions_mut().find(|chat| chat.thread_id == id) {
            chat.automatic_title.cancel();
        }
    }

    pub(super) fn start_automatic_title(&mut self, backend: &impl AppShellBackend, prompt: &str) {
        if !std::mem::take(&mut self.automatic_title.eligible)
            || self.settings.titles_disabled
            || self.ephemeral
            || self.thread_name.is_some()
            || self.side_parent.is_some()
            || prompt.trim().is_empty()
        {
            return;
        }
        let id = self.thread_id;
        match self.harness() {
            Harness::ClaudeCode => {
                if let Some(host) = backend.claude_host() {
                    drop(host.start_automatic_title(&id.to_string(), prompt, None));
                }
                return;
            }
            Harness::Antigravity => return,
            Harness::Codex => {}
        }
        let Some(client) = backend.app_server_request_handle() else {
            return;
        };
        let luna = self.model_provider_id == "openai"
            && self
                .available_models
                .iter()
                .any(|model| model.model == "gpt-6-luna");
        let options = TemporaryStructuredThreadOptions {
            thread_source: ThreadSource::Feature("thread_title".to_string()),
            model: if luna {
                "gpt-6-luna".to_string()
            } else {
                self.model.clone()
            },
            model_provider: self.model_provider_id.clone(),
            cwd: self.cwd.clone(),
            active_permission_profile: self
                .active_permission_profile
                .as_ref()
                .map(|profile| profile.id.clone()),
            mcp_server_names: Vec::new(),
        };
        let prompt = TitlePrompt::new(prompt, None);
        let attempts = self.automatic_title.attempts.clone();
        let cancel = self.automatic_title.cancellation.clone();
        tokio::spawn(async move {
            let title = prompt
                .generate(|attempt, request| {
                    request_title(
                        &client,
                        &options,
                        &attempts[attempt],
                        &cancel,
                        luna.then_some(ReasoningEffort::Low),
                        request,
                    )
                })
                .await;
            if let Some(title) = title
                && !cancel.is_cancelled()
            {
                let _ = save_if_unnamed(client, id, title, &cancel).await;
            }
        });
    }
}

async fn request_title(
    client: &AppServerRequestHandle,
    options: &TemporaryStructuredThreadOptions,
    slot: &OnceLock<TitleTurn>,
    cancel: &CancellationToken,
    effort: Option<ReasoningEffort>,
    prompt: String,
) -> Option<String> {
    if cancel.is_cancelled() {
        return None;
    }
    let schema = json!({
        "type": "object",
        "properties": {"title": {"type": "string", "minLength": 1, "maxLength": 36}},
        "required": ["title"],
        "additionalProperties": false
    });
    let result = if let AppServerRequestHandle::Cloud(handle) = client {
        tokio::select! {
            _ = cancel.cancelled() => return None,
            _ = tokio::time::sleep(std::time::Duration::from_secs(30)) => return None,
            result = handle.generate_thread_title(&options.model, effort, prompt, schema) => result,
        }
    } else {
        let started = start_temporary_thread(client, options.clone()).await.ok()?;
        let thread = started.thread.id;
        let (sender, events) = mpsc::unbounded_channel();
        // Register before sending turn/start, even if it completes before the reply.
        let _ = slot.set(TitleTurn {
            id: thread.clone(),
            sender,
        });
        run_temporary_structured_turn(
            client.clone(),
            thread,
            prompt,
            schema,
            effort,
            events,
            cancel.clone(),
        )
        .await
    };
    parse_title(&result.ok()?)
}

fn parse_title(text: &str) -> Option<String> {
    let response: serde_json::Value = serde_json::from_str(text).ok()?;
    let title = response.get("title")?.as_str()?.trim();
    (!title.is_empty() && title.chars().count() <= 36 && !title.chars().any(char::is_control))
        .then(|| title.to_string())
}

async fn save_if_unnamed(
    client: AppServerRequestHandle,
    id: ThreadId,
    name: String,
    cancel: &CancellationToken,
) -> Result<()> {
    let thread_id = id.to_string();
    if let AppServerRequestHandle::Cloud(handle) = &client {
        if let Some(Ok(None)) = handle.read_native_thread_name(&thread_id).await
            && !cancel.is_cancelled()
            && let Some(result) = handle
                .save_native_thread_name(ThreadSetNameParams { thread_id, name })
                .await
        {
            result?;
        }
        return Ok(());
    }
    let current: ThreadReadResponse = client
        .request_typed(ClientRequest::ThreadRead {
            request_id: workspace_request_id("automatic-title"),
            params: ThreadReadParams {
                thread_id,
                include_turns: false,
            },
        })
        .await?;
    if current.thread.id == id.to_string()
        && current.thread.name.is_none()
        && !cancel.is_cancelled()
    {
        set_thread_name(client, id, name).await?;
    }
    Ok(())
}

#[cfg(test)]
#[path = "automatic_title_tests.rs"]
mod tests;
