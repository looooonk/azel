//! Live tests against the locally installed, signed-in Claude Code.
//!
//! They spend a small amount of the signed-in subscription on Claude Haiku, so
//! they are ignored by default. Run them with:
//!
//! ```sh
//! just test -p azel-claude-code --run-ignored only
//! ```
//!
//! Each test runs in a temporary directory and loads only project settings, so
//! the user's own hooks and permission rules do not change the outcome. The
//! sessions a test creates are deleted afterwards so they do not appear in the
//! user's Claude Code session list.

#![allow(clippy::expect_used)]

use azel_claude_code::ClaudeCodeBinary;
use azel_claude_code::ClaudeCodeSession;
use azel_claude_code::ClaudeHome;
use azel_claude_code::Compatibility;
use azel_claude_code::SessionLaunch;
use azel_claude_code::SettingSource;
use azel_claude_code::protocol::HostRequest;
use azel_claude_code::protocol::InboundControlRequest;
use azel_claude_code::protocol::InputMessage;
use azel_claude_code::protocol::OutputMessage;
use azel_claude_code::protocol::PermissionDecision;
use azel_claude_code::protocol::PermissionMode;
use azel_claude_code::protocol::ResultMessage;
use azel_claude_code::protocol::StreamEventPayload;
use azel_claude_code::protocol::SystemMessage;
use pretty_assertions::assert_eq;
use std::path::Path;
use std::time::Duration;

const MODEL: &str = "haiku";
const TURN_TIMEOUT: Duration = Duration::from_secs(180);

/// A temporary working directory whose Claude Code sessions are deleted with it.
struct Workspace {
    dir: tempfile::TempDir,
}

impl Workspace {
    fn new() -> Self {
        Self {
            dir: tempfile::tempdir().expect("tempdir"),
        }
    }

    fn path(&self) -> &Path {
        self.dir.path()
    }
}

impl Drop for Workspace {
    fn drop(&mut self) {
        let (Some(home), Ok(cwd)) = (ClaudeHome::locate(), self.dir.path().canonicalize()) else {
            return;
        };
        let Ok(sessions) = home.list_sessions() else {
            return;
        };
        // Claude Code keeps one project directory per working directory, so
        // this removes only sessions that ran in this temporary directory.
        for session in sessions
            .iter()
            .filter(|session| session.cwd.as_deref() == Some(cwd.as_path()))
        {
            if let Some(project) = session.transcript.parent()
                && let Err(error) = std::fs::remove_dir_all(project)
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

fn launch(dir: &Path) -> SessionLaunch {
    SessionLaunch::new(dir)
        .model(MODEL)
        .effort("low")
        .permission_mode(PermissionMode::Default)
        .setting_sources([SettingSource::Project])
}

async fn installed_claude() -> ClaudeCodeBinary {
    let binary = ClaudeCodeBinary::locate()
        .await
        .expect("Claude Code is installed");
    assert!(
        !matches!(binary.compatibility(), Compatibility::TooOld { .. }),
        "installed Claude Code {} is older than Azel supports",
        binary.version()
    );
    assert_eq!(
        binary.missing_flags().await.expect("help"),
        Vec::<&str>::new()
    );
    binary
}

/// Runs a turn to completion, allowing every permission prompt.
/// Returns the result and how many prompts were answered.
async fn finish_turn(session: &mut ClaudeCodeSession) -> (ResultMessage, usize) {
    let mut prompts = 0;
    let turn = async {
        while let Some(message) = session.next_message().await {
            match message {
                OutputMessage::ControlRequest(InboundControlRequest {
                    request_id,
                    request: HostRequest::CanUseTool(request),
                }) => {
                    prompts += 1;
                    session
                        .controller()
                        .respond_to_permission(
                            request_id,
                            PermissionDecision::Allow {
                                updated_input: request.input,
                                updated_permissions: Vec::new(),
                            },
                        )
                        .await
                        .expect("answer prompt");
                }
                OutputMessage::Result(result) => return result,
                _ => {}
            }
        }
        panic!("Claude Code exited before finishing the turn");
    };
    let result = tokio::time::timeout(TURN_TIMEOUT, turn)
        .await
        .expect("turn finishes in time");
    (result, prompts)
}

#[tokio::test]
#[ignore = "live: needs an installed, signed-in Claude Code"]
async fn runs_resumes_and_forks_a_session() {
    let binary = installed_claude().await;
    let dir = Workspace::new();

    let mut session = ClaudeCodeSession::start(&binary, launch(dir.path()))
        .await
        .expect("session starts");
    assert!(
        session
            .initialize_response()
            .models
            .iter()
            .any(|model| model.value == MODEL),
        "the initialize reply lists {MODEL}"
    );
    session
        .controller()
        .send_text(
            "Use the Write tool to create notes.txt containing the word azel. \
             Then reply with the single word: done.",
        )
        .await
        .expect("send turn");
    let (written, prompts) = finish_turn(&mut session).await;
    assert_eq!((written.is_error, prompts), (false, 1));
    assert_eq!(
        std::fs::read_to_string(dir.path().join("notes.txt"))
            .expect("notes.txt was written")
            .trim(),
        "azel"
    );
    assert!(session.shutdown().await.expect("exit").success());

    let mut resumed = ClaudeCodeSession::start(
        &binary,
        launch(dir.path()).resume(written.session_id.clone()),
    )
    .await
    .expect("resume starts");
    resumed
        .controller()
        .send_text("Which word did you write to notes.txt? Reply with only that word.")
        .await
        .expect("send turn");
    let (recalled, _) = finish_turn(&mut resumed).await;
    assert_eq!(recalled.session_id, written.session_id);
    assert!(
        recalled
            .result
            .unwrap_or_default()
            .to_lowercase()
            .contains("azel"),
        "the resumed session remembers the earlier turn"
    );
    resumed.shutdown().await.expect("exit");

    let mut forked =
        ClaudeCodeSession::start(&binary, launch(dir.path()).fork(written.session_id.clone()))
            .await
            .expect("fork starts");
    forked
        .controller()
        .send_text("Reply with only the word: forked")
        .await
        .expect("send turn");
    let (copy, _) = finish_turn(&mut forked).await;
    assert!(!copy.is_error);
    assert_ne!(copy.session_id, written.session_id);
    forked.shutdown().await.expect("exit");
}

/// The compatibility workflow runs this weekly against the newest Claude Code,
/// which needs no sign-in, so a new release is noticed before users hit it.
#[tokio::test]
#[ignore = "live: needs an installed Claude Code; signing in is not required"]
async fn the_installed_release_is_tested() {
    let binary = ClaudeCodeBinary::locate()
        .await
        .expect("Claude Code is installed");
    let missing = binary.missing_flags().await.expect("help");

    assert_eq!(
        (binary.compatibility(), missing),
        (Compatibility::Supported, Vec::new()),
        "Claude Code {} is outside the tested releases {:?}; run the live tests against it, \
         record fresh fixtures, and raise the tested release in version.rs",
        binary.version(),
        azel_claude_code::supported_versions(),
    );
}

#[test]
#[ignore = "live: reads the local Claude home"]
fn indexes_the_local_claude_home() {
    let home = ClaudeHome::locate().expect("a home directory");
    let started = std::time::Instant::now();
    let sessions = home.list_sessions().expect("sessions are readable");
    let running = home.running_sessions().expect("registry is readable");

    assert!(
        sessions
            .iter()
            .all(|session| uuid::Uuid::parse_str(&session.id).is_ok()),
        "every stored session is named by its UUID"
    );
    assert!(
        sessions
            .windows(2)
            .all(|pair| pair[0].modified >= pair[1].modified),
        "sessions are listed newest first"
    );
    eprintln!(
        "indexed {} stored and {} running sessions in {:?}",
        sessions.len(),
        running.len(),
        started.elapsed()
    );
}

/// Azel keeps its permission menu in step with the modes Claude Code reports,
/// which include the ones Claude Code switches to on its own, such as leaving
/// plan mode once a plan is approved.
#[tokio::test]
#[ignore = "live: needs an installed, signed-in Claude Code"]
async fn reports_permission_mode_changes() {
    let binary = installed_claude().await;
    let dir = Workspace::new();
    let mut session = ClaudeCodeSession::start(&binary, launch(dir.path()))
        .await
        .expect("session starts");

    session
        .controller()
        .set_permission_mode(PermissionMode::Plan)
        .await
        .expect("permission mode changes");
    session
        .controller()
        .send_text("Reply with only the word: ready")
        .await
        .expect("send turn");
    let mut reported = Vec::new();
    let turn = async {
        while let Some(message) = session.next_message().await {
            match message {
                OutputMessage::System(SystemMessage::Status {
                    permission_mode: Some(mode),
                    ..
                }) => reported.push(("status", mode)),
                OutputMessage::System(SystemMessage::Init(init)) => {
                    reported.push(("init", init.permission_mode));
                }
                OutputMessage::Result(_) => return,
                _ => {}
            }
        }
        panic!("Claude Code exited before finishing the turn");
    };
    tokio::time::timeout(TURN_TIMEOUT, turn)
        .await
        .expect("turn finishes in time");

    assert_eq!(
        reported,
        vec![
            ("status", PermissionMode::Plan),
            ("init", PermissionMode::Plan)
        ]
    );
    session.shutdown().await.expect("exit");
}

#[tokio::test]
#[ignore = "live: needs an installed, signed-in Claude Code"]
async fn interrupts_a_turn_and_keeps_the_session_usable() {
    let binary = installed_claude().await;
    let dir = Workspace::new();
    let mut session = ClaudeCodeSession::start(&binary, launch(dir.path()))
        .await
        .expect("session starts");

    session
        .controller()
        .set_permission_mode(PermissionMode::AcceptEdits)
        .await
        .expect("permission mode changes");
    session
        .controller()
        .send_text("Count from 1 to 400, one number per line, with no other text.")
        .await
        .expect("send turn");
    let streaming = async {
        while let Some(message) = session.next_message().await {
            if let OutputMessage::StreamEvent(event) = message
                && matches!(event.event, StreamEventPayload::ContentBlockDelta { .. })
            {
                return;
            }
        }
        panic!("Claude Code exited before streaming");
    };
    tokio::time::timeout(TURN_TIMEOUT, streaming)
        .await
        .expect("the turn starts streaming");
    session
        .controller()
        .interrupt()
        .await
        .expect("interrupt is accepted");
    let (interrupted, _) = finish_turn(&mut session).await;
    assert!(
        interrupted.result.unwrap_or_default().matches('\n').count() < 399,
        "the interrupted turn stops before finishing"
    );

    session
        .controller()
        .send_text("Reply with only the word: still-here")
        .await
        .expect("send turn");
    let (after, _) = finish_turn(&mut session).await;
    assert_eq!(
        (after.is_error, after.result.as_deref().map(str::trim)),
        (false, Some("still-here"))
    );
    session.shutdown().await.expect("exit");
}

#[tokio::test]
#[ignore = "live: needs an installed, signed-in Claude Code"]
async fn forks_a_session_before_a_later_prompt() {
    let workspace = Workspace::new();
    let claude = installed_claude().await;
    let source = uuid::Uuid::new_v4().to_string();
    let first_prompt = uuid::Uuid::new_v4().to_string();
    let second_prompt = uuid::Uuid::new_v4().to_string();
    let mut session =
        ClaudeCodeSession::start(&claude, launch(workspace.path()).with_session_id(&source))
            .await
            .expect("start");
    for (record, word) in [(&first_prompt, "APPLE"), (&second_prompt, "BANANA")] {
        let prompt =
            InputMessage::user_text(format!("Remember the word {word}. Reply with only OK."))
                .with_uuid(record);
        session
            .controller()
            .send_user(prompt)
            .await
            .expect("send turn");
        finish_turn(&mut session).await;
    }
    session.shutdown().await.expect("shutdown");

    // Azel chose the prompt record IDs, so it can find where the second turn begins.
    let home = ClaudeHome::locate().expect("Claude home");
    let transcript = home
        .transcript_path(&source)
        .expect("read sessions")
        .expect("the session was saved");
    let records = azel_claude_code::read_transcript(&transcript).expect("transcript");
    let position = |uuid: &str| {
        records
            .iter()
            .position(|record| record.get("uuid").and_then(serde_json::Value::as_str) == Some(uuid))
            .expect("prompt record")
    };
    let reply = records[position(&first_prompt)..position(&second_prompt)]
        .iter()
        .rev()
        .find(|record| record.get("type").and_then(serde_json::Value::as_str) == Some("assistant"))
        .and_then(|record| record.get("uuid").and_then(serde_json::Value::as_str))
        .expect("a reply to the first prompt")
        .to_string();

    let copy = uuid::Uuid::new_v4().to_string();
    let launch = launch(workspace.path())
        .fork(&source)
        .with_session_id(&copy)
        .resume_at(reply);
    let mut fork = ClaudeCodeSession::start(&claude, launch)
        .await
        .expect("fork");
    fork.controller()
        .send_text("List every word I asked you to remember, comma separated, nothing else.")
        .await
        .expect("send turn");
    let (answer, _) = finish_turn(&mut fork).await;
    fork.shutdown().await.expect("shutdown");
    let words = answer.result.unwrap_or_default().to_uppercase();
    assert!(
        words.contains("APPLE") && !words.contains("BANANA"),
        "the copy ends before the second prompt: {words}"
    );
}

/// Azel's side chats copy a session without storing the copy, sessions can
/// work in further project roots, and limits are read from a process that
/// never runs a turn and stores nothing.
#[tokio::test]
#[ignore = "live: needs an installed, signed-in Claude Code"]
async fn forks_without_storing_and_reads_limits_without_a_turn() {
    let claude = installed_claude().await;
    let workspace = Workspace::new();
    let other_root = tempfile::tempdir().expect("tempdir");
    let home = ClaudeHome::locate().expect("Claude home");

    let source = uuid::Uuid::new_v4().to_string();
    let mut session = ClaudeCodeSession::start(
        &claude,
        launch(workspace.path())
            .with_session_id(&source)
            .additional_dirs([other_root.path()]),
    )
    .await
    .expect("session with a second project root starts");
    session
        .controller()
        .send_text("Remember the word PLUM. Reply with only: ok")
        .await
        .expect("send turn");
    let (remembered, _) = finish_turn(&mut session).await;
    assert!(!remembered.is_error);
    session.shutdown().await.expect("exit");

    let side = uuid::Uuid::new_v4().to_string();
    let mut fork = ClaudeCodeSession::start(
        &claude,
        launch(workspace.path())
            .fork(&source)
            .with_session_id(&side)
            .ephemeral(),
    )
    .await
    .expect("side fork starts");
    fork.controller()
        .send_text("Which word did I ask you to remember? Reply with only that word.")
        .await
        .expect("send turn");
    let (recalled, _) = finish_turn(&mut fork).await;
    fork.shutdown().await.expect("exit");
    assert!(
        recalled
            .result
            .unwrap_or_default()
            .to_uppercase()
            .contains("PLUM"),
        "the side fork continues from its source"
    );

    let probe_id = uuid::Uuid::new_v4().to_string();
    let probe = ClaudeCodeSession::start(
        &claude,
        launch(workspace.path())
            .with_session_id(&probe_id)
            .ephemeral(),
    )
    .await
    .expect("probe starts");
    let usage = probe
        .controller()
        .request(azel_claude_code::protocol::ClaudeRequest::GetUsage {
            skip_behaviors: true,
        })
        .await;
    probe.shutdown().await.expect("exit");
    assert!(
        usage.is_ok(),
        "limits are readable without a turn: {usage:?}"
    );

    let stored = |id: &str| home.transcript_path(id).expect("lookup").is_some();
    assert_eq!(
        (stored(&source), stored(&side), stored(&probe_id)),
        (true, false, false)
    );
}
