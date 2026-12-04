//! Live tests of the host against the locally installed, signed-in Claude Code.
//!
//! They spend a small amount of the signed-in subscription on Claude Haiku, so
//! they are ignored by default. Run them with:
//!
//! ```sh
//! just test -p azel-claude-bridge --run-ignored only
//! ```
//!
//! Each test works in a temporary directory and keeps Azel's own store in
//! another, so nothing of the user's is changed. The sessions a test creates
//! are deleted afterwards so they do not appear in the user's session list.

#![allow(clippy::expect_used)]

use azel_claude_bridge::ClaudeHome;
use azel_claude_bridge::ClaudeHost;
use azel_claude_bridge::HostEvent;
use azel_claude_bridge::PermissionMode;
use azel_claude_bridge::QueueOutcome;
use azel_claude_bridge::ThreadSettings;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::TurnStatus;
use codex_app_server_protocol::UserInput;
use codex_utils_absolute_path::AbsolutePathBuf;
use pretty_assertions::assert_eq;
use std::path::Path;
use std::path::PathBuf;
use std::time::Duration;
use tokio::sync::mpsc::UnboundedReceiver;

const TURN_TIMEOUT: Duration = Duration::from_secs(180);

/// A temporary working directory whose Claude Code sessions are deleted with it.
struct Workspace {
    dir: tempfile::TempDir,
    /// Where Claude Code keeps this directory's sessions, once a test has
    /// seen one there. The folder outlives the sessions deleted from it.
    project: Option<PathBuf>,
}

impl Workspace {
    fn new() -> Self {
        Self {
            dir: tempfile::tempdir().expect("tempdir"),
            project: None,
        }
    }

    /// The directory as Claude Code records it.
    fn cwd(&self) -> AbsolutePathBuf {
        let resolved = self.dir.path().canonicalize().expect("temporary directory");
        AbsolutePathBuf::try_from(resolved).expect("absolute path")
    }
}

impl Drop for Workspace {
    fn drop(&mut self) {
        // Claude Code keeps one project directory per working directory, so
        // this removes only sessions that ran in this temporary directory.
        let mut projects: Vec<PathBuf> = self.project.take().into_iter().collect();
        if let (Some(home), Ok(cwd)) = (ClaudeHome::locate(), self.dir.path().canonicalize())
            && let Ok(sessions) = home.list_sessions()
        {
            projects.extend(
                sessions
                    .iter()
                    .filter(|session| session.cwd.as_deref() == Some(cwd.as_path()))
                    .filter_map(|session| session.transcript.parent())
                    .map(PathBuf::from),
            );
        }
        for project in projects {
            if let Err(error) = std::fs::remove_dir_all(&project)
                && error.kind() != std::io::ErrorKind::NotFound
            {
                eprintln!(
                    "could not remove test sessions in {}: {error}",
                    project.display()
                );
            }
        }
    }
}

fn haiku(permission_mode: PermissionMode) -> ThreadSettings {
    ThreadSettings {
        model: Some("haiku".to_string()),
        effort: Some("low".to_string()),
        permission_mode: Some(permission_mode),
        fast_mode: None,
    }
}

fn text(text: &str) -> Vec<UserInput> {
    vec![UserInput::Text {
        text: text.to_string(),
        text_elements: Vec::new(),
    }]
}

/// How one turn of a session went, as the host reported it.
#[derive(Debug)]
struct TurnReport {
    started: Option<String>,
    prompts: Vec<String>,
    reply: String,
    ended: String,
    status: TurnStatus,
}

impl TurnReport {
    /// Whether this is the turn `turn_id`, announced before it ended, with
    /// exactly `prompt` shown as the user's message.
    fn ran(&self, turn_id: &str, prompt: &str) -> bool {
        self.started.as_deref() == Some(turn_id)
            && self.ended == turn_id
            && self.prompts == [prompt]
    }

    fn says(&self, word: &str) -> bool {
        self.reply.to_lowercase().contains(word)
    }
}

/// Reads what the host reports about `thread_id` until `done` accepts a
/// notification, which is returned.
async fn next_matching(
    events: &mut UnboundedReceiver<HostEvent>,
    thread_id: &str,
    mut done: impl FnMut(&ServerNotification) -> bool,
) -> ServerNotification {
    let wait = async {
        loop {
            match events.recv().await.expect("the host is running") {
                HostEvent::Notification(notification) => {
                    if done(&notification) {
                        return *notification;
                    }
                }
                HostEvent::Request(request) => {
                    panic!("unexpected request for {thread_id}: {request:?}")
                }
            }
        }
    };
    tokio::time::timeout(TURN_TIMEOUT, wait)
        .await
        .expect("the host reports in time")
}

/// Follows a session until its running turn ends.
async fn turn_end(events: &mut UnboundedReceiver<HostEvent>, thread_id: &str) -> TurnReport {
    let mut started = None;
    let mut prompts = Vec::new();
    let mut reply = String::new();
    let ended = next_matching(events, thread_id, |notification| {
        match notification {
            ServerNotification::TurnStarted(turn) if turn.thread_id == thread_id => {
                started = Some(turn.turn.id.clone());
            }
            ServerNotification::ItemCompleted(item) if item.thread_id == thread_id => {
                match &item.item.payload {
                    ThreadItemPayload::UserMessage { content, .. } => {
                        prompts.extend(content.iter().filter_map(|input| match input {
                            UserInput::Text { text, .. } => Some(text.clone()),
                            _ => None,
                        }));
                    }
                    ThreadItemPayload::AgentMessage { text, .. } => reply.push_str(text),
                    _ => {}
                }
            }
            ServerNotification::TurnCompleted(turn) => return turn.thread_id == thread_id,
            _ => {}
        }
        false
    })
    .await;
    let ServerNotification::TurnCompleted(ended) = ended else {
        unreachable!("only a finished turn ends the wait");
    };
    TurnReport {
        started,
        prompts,
        reply,
        ended: ended.turn.id,
        status: ended.turn.status,
    }
}

/// The path a session takes through Azel: warmed up, adopted, sent a message
/// with another queued behind it, interrupted, copied into a side chat, and
/// reopened by a later launch with the mode it was started in.
#[tokio::test]
#[ignore = "live: needs an installed, signed-in Claude Code"]
async fn runs_queued_interrupted_side_and_reopened_turns() {
    let mut workspace = Workspace::new();
    let azel_home = tempfile::tempdir().expect("tempdir");
    let home = ClaudeHome::locate().expect("Claude home");
    let transcript = |id: &str| home.transcript_path(id).expect("lookup");
    let cwd = workspace.cwd();
    let (host, mut events) = ClaudeHost::new(azel_home.path());

    let catalog = host.warm_up(&cwd).await.expect("warm up");
    assert!(!catalog.models.is_empty());
    let opened = host
        .start_thread(cwd.clone(), haiku(PermissionMode::AcceptEdits))
        .await
        .expect("start");
    let id = opened.thread.id;

    // A message sent while a turn runs waits for that turn to end.
    let first = host
        .start_turn(
            &id,
            text("Reply with only the word: one"),
            "first".to_string(),
            ThreadSettings::default(),
        )
        .await
        .expect("turn starts");
    let queued = host
        .queue_add(
            &id,
            text("Reply with only the word: two"),
            "second".to_string(),
        )
        .await
        .expect("queue");
    assert!(matches!(queued, QueueOutcome::Queued(_)), "{queued:?}");
    let one = turn_end(&mut events, &id).await;
    let two = turn_end(&mut events, &id).await;
    assert!(
        one.ran(&first.id, "Reply with only the word: one")
            && one.status == TurnStatus::Completed
            && one.says("one"),
        "{one:?}"
    );
    assert!(
        two.started.as_deref() == Some(two.ended.as_str())
            && two.ended != one.ended
            && two.prompts == ["Reply with only the word: two"]
            && two.status == TurnStatus::Completed
            && two.says("two"),
        "{two:?}"
    );

    // An interrupted turn ends as interrupted, and the next one is its own.
    let long = host
        .start_turn(
            &id,
            text("Write the numbers from 1 to 400, one per line, with no other text."),
            "long".to_string(),
            ThreadSettings::default(),
        )
        .await
        .expect("turn starts");
    next_matching(&mut events, &id, |notification| {
        matches!(notification, ServerNotification::AgentMessageDelta(delta) if delta.thread_id == id)
    })
    .await;
    host.interrupt(&id).await.expect("interrupt");
    let stopped = turn_end(&mut events, &id).await;
    assert_eq!(
        (stopped.ended == long.id, stopped.status),
        (true, TurnStatus::Interrupted)
    );
    let after = host
        .start_turn(
            &id,
            text("Reply with only the word: three"),
            "third".to_string(),
            ThreadSettings::default(),
        )
        .await
        .expect("turn starts");
    let three = turn_end(&mut events, &id).await;
    assert!(
        three.ran(&after.id, "Reply with only the word: three")
            && three.status == TurnStatus::Completed
            && three.says("three"),
        "{three:?}"
    );

    // A side chat continues from the session and stores nothing.
    let side = host
        .fork_side_thread(&id, haiku(PermissionMode::AcceptEdits), cwd.clone())
        .await
        .expect("side chat");
    let side_id = side.thread.id.clone();
    host.start_turn(
        &side_id,
        text("Which was the first word I asked you to reply with? Reply with only that word."),
        "side".to_string(),
        ThreadSettings::default(),
    )
    .await
    .expect("turn starts");
    let recalled = turn_end(&mut events, &side_id).await;
    assert!(
        side.thread.ephemeral && recalled.status == TurnStatus::Completed && recalled.says("one"),
        "{recalled:?}"
    );
    host.close(&side_id).await;
    host.shutdown().await;
    workspace.project = transcript(&id)
        .as_deref()
        .and_then(Path::parent)
        .map(PathBuf::from);
    assert_eq!(
        (workspace.project.is_some(), transcript(&side_id)),
        (true, None)
    );

    // A later launch reopens the session in the mode it was started in,
    // whatever new sessions default to by then. What the stored history
    // shows of the interrupted turn is the history reader's to test.
    let (later, mut later_events) = ClaudeHost::new(azel_home.path());
    let reopened = later
        .resume_thread(&id, haiku(PermissionMode::Plan), cwd.clone())
        .await
        .expect("resume");
    assert_eq!(
        (
            reopened
                .turns
                .iter()
                .map(|turn| turn.status.clone())
                .collect::<Vec<_>>(),
            later
                .thread_settings(&id)
                .and_then(|settings| settings.permission_mode),
        ),
        (
            vec![
                TurnStatus::Completed,
                TurnStatus::Completed,
                TurnStatus::Interrupted,
                TurnStatus::Completed
            ],
            Some(PermissionMode::AcceptEdits),
        )
    );
    let again = later
        .start_turn(
            &id,
            text("Reply with only the word: four"),
            "fourth".to_string(),
            ThreadSettings::default(),
        )
        .await
        .expect("turn starts");
    let four = turn_end(&mut later_events, &id).await;
    assert!(
        four.ran(&again.id, "Reply with only the word: four")
            && four.status == TurnStatus::Completed
            && four.says("four"),
        "{four:?}"
    );

    later.delete(&id).await.expect("delete");
    later.shutdown().await;
    assert_eq!(transcript(&id), None);
}
