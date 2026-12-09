// The stand-in `claude` is a shell script.
#![cfg(unix)]

use super::super::test_support::Fake;
use super::super::test_support::FakeClaude;
use super::super::test_support::text;
use super::*;
use crate::PermissionMode;
use crate::QueueOutcome;
use pretty_assertions::assert_eq;

const STORED: &str = "0b7f4f0e-6a56-4a5e-9d0c-3f1f6f7a1c11";

async fn start(claude: &FakeClaude) -> String {
    let opened = claude
        .host
        .start_thread(claude.cwd(), ThreadSettings::default())
        .await
        .expect("start");
    opened.thread.id
}

async fn send(claude: &FakeClaude, id: &str, message: &str) -> Result<Turn, BridgeError> {
    claude
        .host
        .start_turn(
            id,
            text(message),
            "client".to_string(),
            ThreadSettings::default(),
        )
        .await
}

fn user_messages(claude: &FakeClaude) -> usize {
    claude
        .input()
        .iter()
        .filter(|line| line.contains(r#""type":"user""#))
        .count()
}

#[tokio::test]
async fn a_turn_is_reported_in_order_once_claude_code_has_it() {
    let mut claude = FakeClaude::new();
    let id = start(&claude).await;
    send(&claude, &id, "hello").await.expect("turn starts");

    assert_eq!(
        claude.events_until("status Idle").await,
        vec![
            "turn started",
            "status Active { active_flags: [] }",
            "user message hello",
            "item completed",
            "item started",
            "item completed",
            "ThreadTokenUsageUpdated(ThreadTokenUsage",
            "turn completed Completed",
            "status Idle",
        ]
    );
    claude.host.shutdown().await;
}

#[tokio::test]
async fn a_turn_claude_code_never_received_is_not_reported() {
    let mut claude = FakeClaude::new();
    claude.store_session(STORED);
    // The session's folder is gone, so no process can start for it.
    let gone = claude.dir(/*name*/ "gone");
    std::fs::remove_dir(gone.as_path()).expect("remove folder");
    claude
        .host
        .resume_thread(STORED, ThreadSettings::default(), gone)
        .await
        .expect("resume");
    std::fs::remove_dir(claude.cwd().as_path()).expect("remove folder");

    for _ in 0..2 {
        // Not left busy: the second message fails the same way instead of
        // queueing behind a turn that never started.
        let failed = send(&claude, STORED, "hello").await.expect_err("fails");
        assert!(
            failed.to_string().contains("is not available"),
            "unexpected error: {failed}"
        );
    }
    assert_eq!(
        (
            claude.pending_events(),
            claude.host.queue_list(STORED).expect("queue").len()
        ),
        (Vec::<String>::new(), 0)
    );
}

#[tokio::test]
async fn messages_queued_when_claude_code_exits_can_be_started_again() {
    let mut claude = FakeClaude::new();
    let id = start(&claude).await;
    send(&claude, &id, "HOLD").await.expect("turn starts");
    claude.events_until("status Active").await;
    send(&claude, &id, "second").await.expect("queued");
    claude
        .host
        .steer(&id, text("EXIT"), "steer".to_string())
        .await
        .expect("steered");

    let exited = claude.events_until("queue changed").await;
    let exited = claude
        .events_until("queue changed")
        .await
        .into_iter()
        .chain(exited)
        .collect::<Vec<_>>();
    assert!(
        exited.contains(&"turn completed Failed".to_string())
            && exited.contains(&"status Idle".to_string()),
        "unexpected events: {exited:#?}"
    );
    claude.host.close(&id).await;
    let queued = claude.host.queue_list(&id).expect("queue");
    assert_eq!(queued.len(), 1);

    // Starting the queued message brings Claude Code back.
    let turn = claude.host.queue_start(&id).await.expect("starts");
    assert_eq!(turn.id, queued[0].id);
    let restarted = claude.events_until("status Idle").await;
    assert_eq!(
        (
            restarted.contains(&"user message second".to_string()),
            claude.launches().len(),
            claude.host.queue_list(&id).expect("queue").len(),
        ),
        (true, 2, 0)
    );
    claude.host.shutdown().await;
}

#[tokio::test]
async fn a_queued_message_starts_when_the_running_turn_ends() {
    let mut claude = FakeClaude::new();
    let id = start(&claude).await;
    let running = send(&claude, &id, "HOLD").await.expect("turn starts");
    let queued = claude
        .host
        .queue_add(&id, text("second"), "queued".to_string())
        .await
        .expect("queued");
    assert!(matches!(queued, QueueOutcome::Queued(_)));
    claude.events_until("queue changed").await;

    // A late stop for the previous turn must leave this turn running.
    claude
        .host
        .interrupt_turn(&id, "earlier-turn")
        .await
        .expect("stale stop");
    assert!(
        !claude
            .input()
            .iter()
            .any(|line| line.contains(r#""subtype":"interrupt""#))
    );
    claude
        .host
        .interrupt_turn(&id, &running.id)
        .await
        .expect("interrupt");
    assert_eq!(
        claude.events_until("status Idle").await,
        vec![
            "ThreadTokenUsageUpdated(ThreadTokenUsage",
            "turn completed Interrupted",
            "turn started",
            "status Active { active_flags: [] }",
            "user message second",
            "item completed",
            "queue changed",
            "item started",
            "item completed",
            "ThreadTokenUsageUpdated(ThreadTokenUsage",
            "turn completed Completed",
            "status Idle",
        ]
    );
    claude.host.shutdown().await;
}

#[tokio::test]
async fn a_queued_turns_settings_wait_for_its_turn() {
    let mut claude = FakeClaude::new();
    let id = start(&claude).await;
    send(&claude, &id, "HOLD").await.expect("turn starts");
    claude.events_until("status Active").await;
    claude
        .host
        .start_turn(
            &id,
            text("second"),
            "client".to_string(),
            ThreadSettings {
                model: Some("opus".to_string()),
                ..ThreadSettings::default()
            },
        )
        .await
        .expect("queued");
    let set_model = |claude: &FakeClaude| {
        claude
            .input()
            .iter()
            .position(|line| line.contains(r#""subtype":"set_model""#))
    };
    // The running turn keeps the model it started with.
    assert_eq!(
        (set_model(&claude), claude.host.thread_settings(&id)),
        (None, Some(ThreadSettings::default()))
    );

    claude.host.interrupt(&id).await.expect("interrupt");
    claude.events_until("user message second").await;
    claude
        .until("Claude Code has read the queued message", |claude| {
            user_messages(claude) == 2
        })
        .await;
    let input = claude.input();
    let second = input.iter().position(|line| line.contains("second"));
    assert!(
        set_model(&claude).is_some() && set_model(&claude) < second,
        "the model must change just before the queued turn: {input:#?}"
    );
    claude.host.shutdown().await;
}

#[tokio::test]
async fn an_interrupt_while_claude_code_starts_cancels_the_turn() {
    let mut claude = FakeClaude::with(Fake {
        start_delay: "0.4",
        ..Fake::default()
    });
    claude.store_session(STORED);
    claude
        .host
        .resume_thread(STORED, ThreadSettings::default(), claude.cwd())
        .await
        .expect("resume");

    let host = claude.host.clone();
    let starting = tokio::spawn(async move {
        host.start_turn(
            STORED,
            text("hello"),
            "client".to_string(),
            ThreadSettings::default(),
        )
        .await
    });
    claude
        .until("Claude Code is starting", |claude| {
            claude.launches().len() == 1
        })
        .await;
    claude.host.interrupt(STORED).await.expect("interrupt");

    let cancelled = starting.await.expect("joined").expect_err("cancelled");
    assert_eq!(
        (
            cancelled.to_string(),
            user_messages(&claude),
            claude.pending_events(),
        ),
        (
            "the turn was cancelled before it started".to_string(),
            0,
            Vec::<String>::new()
        )
    );
    // The session is free for the next message.
    send(&claude, STORED, "hello").await.expect("turn starts");
    claude.events_until("status Idle").await;
    claude.host.shutdown().await;
}

#[tokio::test]
async fn a_steered_message_is_reported_once_claude_code_has_it() {
    let mut claude = FakeClaude::new();
    let id = start(&claude).await;
    let turn = send(&claude, &id, "HOLD").await.expect("turn starts");
    claude.events_until("item completed").await;

    let steered = claude
        .host
        .steer(&id, text("also this"), "steer".to_string())
        .await
        .expect("steered");
    assert_eq!(steered, turn.id);
    assert_eq!(
        claude.events_until("item completed").await,
        vec!["user message also this", "item completed"]
    );
    claude
        .until("Claude Code has read both messages", |claude| {
            user_messages(claude) == 2
        })
        .await;
    claude.host.shutdown().await;
}

#[tokio::test]
async fn interrupting_a_session_with_nothing_running_is_not_an_error() {
    let claude = FakeClaude::new();
    claude.store_session(STORED);
    claude
        .host
        .resume_thread(STORED, ThreadSettings::default(), claude.cwd())
        .await
        .expect("resume");
    assert!(claude.host.interrupt(STORED).await.is_ok());
    assert!(claude.host.interrupt("not-open").await.is_ok());
    assert_eq!(claude.launches().len(), 0);
}

#[tokio::test]
async fn a_prompt_claude_code_withdraws_leaves_the_screen() {
    let mut claude = FakeClaude::new();
    let id = start(&claude).await;
    send(&claude, &id, "WITHDRAW").await.expect("turn starts");

    let events = claude.events_until("resolved").await;
    let request = events
        .iter()
        .find_map(|event| event.strip_prefix("request "))
        .expect("a prompt was shown");
    assert_eq!(events.last(), Some(&format!("resolved {request}")));
    // Answering it now fails, and the TUI already knows why.
    let late = claude
        .host
        .resolve(
            &RequestId::String(request.to_string()),
            serde_json::json!({"decision": "accept"}),
        )
        .await;
    assert!(matches!(late, Err(BridgeError::UnknownPrompt)));
    claude.host.shutdown().await;
}

#[tokio::test]
async fn a_prompt_leaves_the_screen_when_claude_code_exits() {
    let mut claude = FakeClaude::new();
    let id = start(&claude).await;
    send(&claude, &id, "ASK").await.expect("turn starts");
    let events = claude.events_until("request").await;
    let request = events
        .last()
        .and_then(|event| event.strip_prefix("request "))
        .expect("a prompt was shown")
        .to_string();

    claude
        .host
        .steer(&id, text("EXIT"), "steer".to_string())
        .await
        .expect("steered");
    let exited = claude.events_until("resolved").await;
    assert_eq!(exited.last(), Some(&format!("resolved {request}")));
}

#[tokio::test]
async fn an_answer_that_does_not_fit_leaves_the_prompt_waiting() {
    let mut claude = FakeClaude::new();
    let id = start(&claude).await;
    send(&claude, &id, "ASK").await.expect("turn starts");
    let events = claude.events_until("request").await;
    let request = events
        .last()
        .and_then(|event| event.strip_prefix("request "))
        .expect("a prompt was shown");
    let request = RequestId::String(request.to_string());

    let misfit = claude
        .host
        .resolve(&request, serde_json::json!({"decision": 7}))
        .await;
    assert!(matches!(misfit, Err(BridgeError::Answer(_))));
    claude
        .host
        .resolve(&request, serde_json::json!({"decision": "accept"}))
        .await
        .expect("answered");
    let finished = claude.events_until("status Idle").await;
    assert!(
        finished.contains(&"turn completed Completed".to_string())
            && !finished.iter().any(|event| event.starts_with("resolved")),
        "unexpected events: {finished:#?}"
    );
    claude.host.shutdown().await;
}

#[tokio::test]
async fn a_chat_reopens_in_the_permission_mode_chosen_in_it() {
    let mut claude = FakeClaude::new();
    let opened = claude
        .host
        .start_thread(
            claude.cwd(),
            ThreadSettings {
                permission_mode: Some(PermissionMode::AcceptEdits),
                ..ThreadSettings::default()
            },
        )
        .await
        .expect("start");
    let id = opened.thread.id;
    send(&claude, &id, "hello").await.expect("turn starts");
    claude.events_until("status Idle").await;
    claude.host.close(&id).await;
    claude.store_session(STORED);
    // A chat that is not open still reports its mode, so a client shows it.
    assert_eq!(
        (
            claude.host.thread_settings(&id),
            claude.host.permission_mode(&id)
        ),
        (None, Some(PermissionMode::AcceptEdits))
    );

    // Full access chosen in some other chat becomes the default for new
    // chats, but not the mode of chats that already exist.
    let other = start(&claude).await;
    claude
        .host
        .update_settings(
            &other,
            ThreadSettings {
                permission_mode: Some(PermissionMode::BypassPermissions),
                ..ThreadSettings::default()
            },
        )
        .await
        .expect("update");
    let defaults = claude.host.default_settings();
    for reopened in [id.as_str(), STORED] {
        claude
            .host
            .resume_thread(reopened, defaults.clone(), claude.cwd())
            .await
            .expect("resume");
    }
    let mode = |id: &str| {
        claude
            .host
            .thread_settings(id)
            .and_then(|settings| settings.permission_mode)
    };
    assert_eq!(
        (defaults.permission_mode, mode(&id), mode(STORED)),
        (
            Some(PermissionMode::BypassPermissions),
            Some(PermissionMode::AcceptEdits),
            None
        )
    );
    claude.host.shutdown().await;
}

#[tokio::test]
async fn plan_mode_is_local_to_its_chat() {
    let claude = FakeClaude::new();
    let id = start(&claude).await;
    for mode in [PermissionMode::Plan, PermissionMode::Default] {
        claude
            .host
            .set_chat_permission(&id, mode.clone())
            .await
            .expect("change mode");
        assert_eq!(
            claude.host.thread_settings(&id).unwrap().permission_mode,
            Some(mode)
        );
        assert_eq!(claude.host.default_settings().permission_mode, None);
    }
    claude.host.shutdown().await;
}
