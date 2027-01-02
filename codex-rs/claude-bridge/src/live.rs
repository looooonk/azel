//! One Claude Code session Azel has opened: its process, if running, and the
//! translator that turns the process's output into app-server events.
//!
//! The process starts on demand. A resumed session that is only being read
//! never starts one, and a new session starts one in the background so its
//! first turn does not wait for Claude Code to launch.

use crate::HostEvent;
use crate::Workspace;
use crate::approvals::Prompt;
use crate::launch_slot::LaunchSlot;
use crate::threads::SessionChoices;
use crate::translate::Translator;
use azel_claude_code::ClaudeCodeController;
use azel_claude_code::ClaudeCodeError;
use azel_claude_code::protocol::InputContent;
use azel_claude_code::protocol::InputMessage;
use azel_claude_code::protocol::PermissionMode;
use codex_app_server_protocol::RequestId;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ServerRequest;
use codex_app_server_protocol::ServerRequestResolvedNotification;
use codex_app_server_protocol::Turn;
use codex_app_server_protocol::UserInput;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::OnceLock;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering;
use tokio::sync::Notify;
use tokio::sync::mpsc;

mod input;
mod process;
mod reader;
mod settings;

pub(crate) use settings::apply_settings;
pub(crate) use settings::keep_permission_mode;
pub(crate) use settings::send_turn;

/// How a session's process is launched until it has a transcript of its own.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Origin {
    /// A session with no transcript yet, started with this ID.
    New,
    /// A stored session, resumed in place.
    Stored,
    /// A copy of another session, which gets its own ID. With `at`, the copy
    /// ends at that assistant message.
    ForkOf { parent: String, at: Option<String> },
}

/// Claude can first save a new parent after the user has opened a side chat.
/// Remember its project once it exists, so deleting the parent later still
/// allows the side chat to remove its own subagent files.
struct SideChatFolder {
    known: OnceLock<PathBuf>,
    home: Option<crate::ClaudeHome>,
    parent: String,
    id: String,
}

impl SideChatFolder {
    fn locate(&self) -> Option<&PathBuf> {
        if let Some(folder) = self.known.get() {
            return Some(folder);
        }
        let transcript = self.home.as_ref()?.transcript_path(&self.parent).ok()??;
        Some(
            self.known
                .get_or_init(|| transcript.with_file_name(&self.id)),
        )
    }
}

/// The effort level that turns on Claude Code's ultracode, which `--effort`
/// accepts at launch.
pub const ULTRACODE_EFFORT: &str = "ultracode";

/// The settings a turn runs with.
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct ThreadSettings {
    /// A model value from the catalog, such as `opus`.
    #[serde(default)]
    pub model: Option<String>,
    /// An effort level, such as `high`.
    #[serde(default)]
    pub effort: Option<String>,
    #[serde(default)]
    pub permission_mode: Option<PermissionMode>,
    /// Whether fast mode is on, for models that support it.
    #[serde(default)]
    pub fast_mode: Option<bool>,
}

/// State shared between the host and a session's reader task.
pub(crate) struct Shared {
    pub(crate) translator: Translator,
    pub(crate) prompts: HashMap<String, Prompt>,
    events: mpsc::UnboundedSender<HostEvent>,
}

impl Shared {
    /// Reports notifications to the TUI. Callers hold the session's lock, so
    /// the TUI sees them in the order the session's state changed.
    pub(crate) fn emit(&mut self, notifications: Vec<ServerNotification>) {
        self.translator.record(&notifications);
        for notification in notifications {
            let _ = self
                .events
                .send(HostEvent::Notification(Box::new(notification)));
        }
    }

    /// Asks the TUI to show a prompt.
    pub(crate) fn request(&self, request: ServerRequest) {
        let _ = self.events.send(HostEvent::Request(Box::new(request)));
    }

    /// Forgets the prompts `dropped` selects and tells the TUI they no longer
    /// wait for an answer, so none stays on screen with nothing to answer.
    pub(crate) fn drop_prompts(&mut self, dropped: impl Fn(&Prompt) -> bool) {
        let ids: Vec<String> = self
            .prompts
            .iter()
            .filter(|(_, prompt)| dropped(prompt))
            .map(|(id, _)| id.clone())
            .collect();
        if ids.is_empty() {
            return;
        }
        let thread_id = self.translator.thread_id().to_string();
        let mut events = Vec::with_capacity(ids.len() + 1);
        for id in ids {
            self.prompts.remove(&id);
            events.push(ServerNotification::ServerRequestResolved(
                ServerRequestResolvedNotification {
                    thread_id: thread_id.clone(),
                    request_id: RequestId::String(id),
                },
            ));
        }
        if self.prompts.is_empty() {
            events.extend(self.translator.waiting_status(/*flag*/ None));
        }
        self.emit(events);
    }
}

/// Serialize the final title write with manual renames, without locking during inference.
#[derive(PartialEq, Eq)]
pub(crate) enum TitleState {
    New,
    Generating,
    Closed,
}

pub(crate) struct LiveSession {
    pub(crate) id: String,
    pub(crate) cwd: AbsolutePathBuf,
    /// Directories besides `cwd` that the session may work in.
    pub(crate) additional_dirs: Vec<AbsolutePathBuf>,
    origin: Origin,
    pub(crate) title: tokio::sync::Mutex<TitleState>,
    /// Whether Claude Code stores a transcript of the session.
    pub(crate) persisted: bool,
    /// The folder Claude Code keeps for a side chat's subagents, which is
    /// removed once the chat's process has exited.
    side_chat_folder: Option<Arc<SideChatFolder>>,
    pub(crate) shared: Arc<Mutex<Shared>>,
    process: LaunchSlot<process::Running>,
    /// The settings most recently applied to the process. The reader keeps
    /// its permission mode current with the mode Claude Code reports.
    pub(crate) applied: Arc<Mutex<ThreadSettings>>,
    /// The settings the next turn should run with.
    pub(crate) desired: Arc<Mutex<ThreadSettings>>,
    /// What to remember about the session once it has run a turn. A session
    /// that never runs one leaves nothing behind.
    pub(crate) unsaved: Mutex<Option<SessionChoices>>,
    /// Counts the user's interrupts, so a turn that was still starting when
    /// one arrived is not sent.
    interrupts: AtomicU64,
    /// Set when the session is closed for good; its process never restarts.
    closed: AtomicBool,
    /// Whether the session closes as soon as its running turn ends.
    pub(crate) closing: AtomicBool,
    /// Wakes whoever waits for the running turn to end.
    idle: Arc<Notify>,
    /// Requests in flight on a session opened only to serve them. `None`
    /// once the TUI has opened the session itself.
    pub(crate) borrowed: Mutex<Option<usize>>,
}

impl LiveSession {
    pub(crate) fn new(
        id: String,
        workspace: Workspace,
        origin: Origin,
        settings: ThreadSettings,
        events: mpsc::UnboundedSender<HostEvent>,
    ) -> Self {
        let translator = Translator::new(id.clone(), workspace.cwd().clone());
        Self {
            id,
            cwd: workspace.cwd().clone(),
            additional_dirs: workspace.additional_dirs().to_vec(),
            title: tokio::sync::Mutex::new(if origin == Origin::New {
                TitleState::New
            } else {
                TitleState::Closed
            }),
            origin,
            persisted: true,
            side_chat_folder: None,
            shared: Arc::new(Mutex::new(Shared {
                translator,
                prompts: HashMap::new(),
                events,
            })),
            process: LaunchSlot::empty(),
            applied: Arc::new(Mutex::new(ThreadSettings::default())),
            desired: Arc::new(Mutex::new(settings)),
            unsaved: Mutex::new(None),
            interrupts: AtomicU64::new(0),
            closed: AtomicBool::new(false),
            closing: AtomicBool::new(false),
            idle: Arc::new(Notify::new()),
            borrowed: Mutex::new(None),
        }
    }

    /// Sets what to remember about the session once it has run a turn.
    pub(crate) fn remembering(self, choices: SessionChoices) -> Self {
        *lock(&self.unsaved) = Some(choices);
        self
    }

    /// Makes this a side chat: a session Claude Code stores no transcript of.
    /// Azel keeps its turns itself, after the `history` it starts from.
    ///
    /// Claude Code still keeps `folder` for the chat once it runs a subagent,
    /// so stopping the chat removes it. It is unknown while the session the
    /// chat copies has no transcript, which Claude Code needs to start the
    /// chat at all.
    pub(crate) fn ephemeral(
        mut self,
        history: Vec<Turn>,
        folder: Option<PathBuf>,
        home: Option<crate::ClaudeHome>,
        parent: &str,
    ) -> Self {
        self.persisted = false;
        let known = OnceLock::new();
        if let Some(folder) = folder {
            let _ = known.set(folder);
        }
        self.side_chat_folder = Some(Arc::new(SideChatFolder {
            known,
            home,
            parent: parent.to_owned(),
            id: self.id.clone(),
        }));
        let translator = Translator::new(self.id.clone(), self.cwd.clone()).with_history(history);
        lock(&self.shared).translator = translator;
        self
    }

    pub(crate) fn emit(&self, events: Vec<ServerNotification>) {
        lock(&self.shared).emit(events);
    }

    /// How many times the user has interrupted the session.
    pub(crate) fn interrupts(&self) -> u64 {
        self.interrupts.load(Ordering::Acquire)
    }

    /// Notes an interrupt, which cancels a turn that has not been sent yet.
    pub(crate) fn note_interrupt(&self) {
        self.interrupts.fetch_add(1, Ordering::AcqRel);
    }

    /// Wakes whoever waits for the session to go idle or stop closing.
    pub(crate) fn notify_idle(&self) {
        self.idle.notify_waiters();
    }

    /// Waits for the running turn to end. Returns false when the session
    /// stopped closing before then.
    pub(crate) async fn idle_while_closing(&self) -> bool {
        loop {
            let mut notified = std::pin::pin!(self.idle.notified());
            notified.as_mut().enable();
            if !self.closing.load(Ordering::Acquire) {
                return false;
            }
            if !lock(&self.shared).translator.is_busy() {
                return true;
            }
            notified.await;
        }
    }

    /// Sends a user turn's input to Claude Code. A turn's ID becomes the
    /// prompt's transcript record ID, so the turn can be found there later.
    pub(crate) async fn send_input(
        controller: &ClaudeCodeController,
        input: &[UserInput],
        record_uuid: Option<&str>,
    ) -> Result<(), ClaudeCodeError> {
        let blocks = input::input_blocks(input);
        let message = match blocks.as_slice() {
            [InputContent::Text { text }] => InputMessage::user_text(text.clone()),
            _ => InputMessage::user_blocks(blocks),
        };
        let message = match record_uuid {
            Some(uuid) => message.with_uuid(uuid),
            None => message,
        };
        controller.send_user(message).await
    }
}

pub(crate) fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}
