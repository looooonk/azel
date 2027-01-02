//! Starting and stopping the process behind a session.

use super::LiveSession;
use super::Origin;
use super::ThreadSettings;
use super::lock;
use super::reader;
use crate::BridgeError;
use crate::launch_slot::Claim;
use crate::launch_slot::SlotState;
use azel_claude_code::ClaudeCodeBinary;
use azel_claude_code::ClaudeCodeController;
use azel_claude_code::ClaudeCodeSession;
use azel_claude_code::SessionLaunch;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::WarningNotification;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;
use tokio::sync::oneshot;
use tokio::task::JoinHandle;

/// A session's process, from its handshake until it is stopped or replaced.
pub(super) struct Running {
    controller: ClaudeCodeController,
    stop: Option<oneshot::Sender<()>>,
    /// Cleared by the reader once the process exits.
    alive: Arc<AtomicBool>,
    /// The task reading the process's output, which ends once it has exited.
    reader: JoinHandle<()>,
}

impl Running {
    /// The controller, unless the process has exited.
    fn live_controller(&self) -> Option<ClaudeCodeController> {
        self.alive
            .load(Ordering::Acquire)
            .then(|| self.controller.clone())
    }
}

impl LiveSession {
    /// Adopts an already-started process, such as the host's spare.
    pub(crate) fn adopt(&self, session: ClaudeCodeSession, applied: ThreadSettings) {
        *lock(&self.applied) = applied;
        self.process.put(self.spawn_reader(session));
    }

    /// Returns a controller for the running process, starting it if needed.
    /// `has_transcript` reports whether Claude Code has stored the session,
    /// and is only asked when a process must start.
    pub(crate) async fn controller(
        &self,
        binary: &ClaudeCodeBinary,
        agent_tools: Option<&str>,
        has_transcript: impl FnOnce() -> bool,
    ) -> Result<ClaudeCodeController, BridgeError> {
        let unknown = || BridgeError::UnknownSession(self.id.clone());
        let claim = self.process.claim(|running| {
            if self.closed.load(Ordering::Acquire) {
                return Some(Err(unknown()));
            }
            running.and_then(Running::live_controller).map(Ok)
        });
        let mut launcher = match claim.await {
            Claim::Settled(settled) => return settled,
            Claim::Launch(launcher) => launcher,
        };
        let desired = lock(&self.desired).clone();
        let mut launch = self.launch(&desired, self.persisted && has_transcript());
        if let Some(config) = agent_tools {
            launch = launch.with_agent_tools(config.to_owned());
        }
        self.warn_of_missing_dirs();
        let session = ClaudeCodeSession::start(binary, launch).await?;
        if let Some(folder) = &self.side_chat_folder {
            folder.locate();
        }
        let controller = session.controller();
        let filled = launcher.try_fill(|| {
            if self.closed.load(Ordering::Acquire) {
                return Err(Box::new(session));
            }
            *lock(&self.applied) = ThreadSettings {
                fast_mode: None,
                ..desired
            };
            Ok(self.spawn_reader(session))
        });
        if let Err(session) = filled {
            // The session was closed while its process was starting. Whoever
            // closed it waits for the launcher, which outlives the process.
            if let Err(error) = session.shutdown().await {
                tracing::debug!("Claude Code did not shut down cleanly: {error}");
            }
            return Err(unknown());
        }
        Ok(controller)
    }

    /// The command line for the session's next process.
    ///
    /// A session's origin says how to create it. Once Claude Code has stored
    /// it, every later process continues that transcript instead, whichever
    /// way the session began: creating a session that exists fails, and so
    /// does resuming one that was never written.
    fn launch(&self, desired: &ThreadSettings, has_transcript: bool) -> SessionLaunch {
        let mut launch = SessionLaunch::new(self.cwd.as_path());
        launch = match &self.origin {
            _ if has_transcript => launch.resume(&self.id),
            Origin::New => launch.with_session_id(&self.id),
            Origin::Stored => launch.resume(&self.id),
            Origin::ForkOf { parent, at } => {
                let fork = launch.fork(parent).with_session_id(&self.id);
                match at {
                    Some(at) => fork.resume_at(at),
                    None => fork,
                }
            }
        };
        if !self.persisted {
            launch = launch.ephemeral();
        }
        // A project root that has since been moved must not stop the session.
        launch = launch.additional_dirs(
            self.additional_dirs
                .iter()
                .map(AbsolutePathBuf::as_path)
                .filter(|dir| dir.is_dir()),
        );
        if let Some(model) = &desired.model {
            launch = launch.model(model);
        }
        if let Some(effort) = &desired.effort {
            launch = launch.effort(effort);
        }
        if let Some(mode) = &desired.permission_mode {
            launch = launch.permission_mode(mode.clone());
        }
        launch
    }

    /// Tells the user which project roots the next process starts without,
    /// because they are no longer directories.
    fn warn_of_missing_dirs(&self) {
        let missing: Vec<String> = self
            .additional_dirs
            .iter()
            .filter(|dir| !dir.as_path().is_dir())
            .map(|dir| dir.as_path().display().to_string())
            .collect();
        if missing.is_empty() {
            return;
        }
        let message = format!(
            "Claude Code is starting without access to {}: not a directory anymore.",
            missing.join(", ")
        );
        self.emit(vec![ServerNotification::Warning(WarningNotification {
            thread_id: Some(self.id.clone()),
            message,
        })]);
    }

    /// The controller of the running process, without starting one.
    pub(crate) fn running_controller(&self) -> Option<ClaudeCodeController> {
        self.process.read(Running::live_controller).flatten()
    }

    /// Closes the session for good and asks its process to exit. Prompts
    /// still waiting are withdrawn. The returned task ends once the process
    /// has exited and, for a side chat, the folder Claude Code kept for it
    /// is removed.
    pub(crate) fn stop(&self) -> Option<JoinHandle<()>> {
        self.closed.store(true, Ordering::Release);
        lock(&self.shared).drop_prompts(|_| true);
        let exited = match self.process.take() {
            SlotState::Ready(mut running) => {
                if let Some(stop) = running.stop.take() {
                    // The reader has already gone when the process exited by itself.
                    let _ = stop.send(());
                }
                Some(running.reader)
            }
            // The launcher shuts the new process down if it finds the session closed.
            SlotState::Launching(launching) => Some(tokio::spawn(launching.ended())),
            SlotState::Empty => None,
        };
        let Some(folder) = self.side_chat_folder.clone() else {
            return exited;
        };
        Some(tokio::spawn(async move {
            // Claude Code writes to the folder for as long as it runs.
            if let Some(exited) = exited {
                // A reader that panicked has nothing left to wait for.
                let _ = exited.await;
            }
            if let Some(folder) = folder.locate()
                && let Err(error) = crate::threads::delete_side_chat_folder(folder)
            {
                tracing::warn!("could not remove what Claude Code kept of a side chat: {error}");
            }
        }))
    }

    fn spawn_reader(&self, session: ClaudeCodeSession) -> Running {
        let controller = session.controller();
        let (stop, stopped) = oneshot::channel();
        let alive = Arc::new(AtomicBool::new(true));
        let reader = tokio::spawn(reader::read_session(
            session,
            stopped,
            reader::Reader {
                shared: self.shared.clone(),
                desired: self.desired.clone(),
                applied: self.applied.clone(),
                controller: controller.clone(),
                alive: alive.clone(),
                idle: self.idle.clone(),
            },
        ));
        Running {
            controller,
            stop: Some(stop),
            alive,
            reader,
        }
    }
}
