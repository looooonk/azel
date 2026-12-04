// The stand-in `claude` is a shell script.
#![cfg(unix)]

use super::super::test_support::FakeClaude;
use super::super::test_support::text;
use crate::ThreadSettings;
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

async fn send(claude: &FakeClaude, id: &str, message: &str) {
    claude
        .host
        .start_turn(
            id,
            text(message),
            "client".to_string(),
            ThreadSettings::default(),
        )
        .await
        .expect("turn starts");
}

#[tokio::test]
async fn a_relaunch_resumes_a_session_only_once_it_was_stored() {
    let mut claude = FakeClaude::new();
    let id = start(&claude).await;

    // The process dies before Claude Code stored anything: the session
    // still has to be created, not resumed.
    send(&claude, &id, "CRASH").await;
    claude.events_until("status Idle").await;
    // This time the message is stored before the process dies.
    send(&claude, &id, "EXIT").await;
    claude.events_until("status Idle").await;
    send(&claude, &id, "hello").await;
    claude.events_until("status Idle").await;

    let flags: Vec<&str> = claude
        .launches()
        .iter()
        .map(|launch| {
            if launch.contains(&format!("--resume {id}")) {
                "resume"
            } else if launch.contains(&format!("--session-id {id}")) {
                "create"
            } else {
                "other"
            }
        })
        .collect();
    assert_eq!(flags, vec!["create", "create", "resume"]);
    claude.host.shutdown().await;
}

#[tokio::test]
async fn a_session_adopted_from_the_spare_resumes_after_a_crash() {
    let mut claude = FakeClaude::new();
    claude.host.warm_up(&claude.cwd()).await.expect("warm up");
    let id = start(&claude).await;
    send(&claude, &id, "EXIT").await;
    claude.events_until("turn completed Failed").await;
    send(&claude, &id, "hello").await;
    claude.events_until("turn completed Completed").await;

    let launches = claude.launches();
    assert_eq!(
        (
            launches.len(),
            launches[1].contains(&format!("--resume {id}"))
        ),
        (2, true)
    );
    claude.host.shutdown().await;
}

#[tokio::test]
async fn closing_a_busy_session_waits_for_its_turn_to_end() {
    let mut claude = FakeClaude::new();
    let id = start(&claude).await;
    send(&claude, &id, "HOLD").await;
    claude.events_until("status Active").await;

    claude.host.close(&id).await;
    assert!(claude.host.thread_settings(&id).is_some());
    assert_eq!(claude.exits(), 0);

    claude.host.interrupt(&id).await.expect("interrupt");
    claude
        .until("the session has closed", |claude| {
            claude.host.thread_settings(&id).is_none() && claude.exits() == 1
        })
        .await;
}

#[tokio::test]
async fn reopening_a_session_cancels_its_pending_close() {
    let mut claude = FakeClaude::new();
    let id = start(&claude).await;
    send(&claude, &id, "HOLD").await;
    claude.events_until("status Active").await;

    claude.host.close(&id).await;
    claude
        .host
        .resume_thread(&id, ThreadSettings::default(), claude.cwd())
        .await
        .expect("resume");
    claude.host.interrupt(&id).await.expect("interrupt");
    claude.events_until("status Idle").await;

    // Give a close that was not cancelled the time to happen.
    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    assert_eq!(
        (claude.host.thread_settings(&id).is_some(), claude.exits()),
        (true, 0)
    );
    claude.host.shutdown().await;
}

#[tokio::test]
async fn renaming_a_chat_that_is_not_open_leaves_no_process_behind() {
    let claude = FakeClaude::new();
    claude.store_session(STORED);

    claude
        .host
        .rename(STORED, "A new name".to_string())
        .await
        .expect("rename");
    claude
        .until("the process has exited", |claude| claude.exits() == 1)
        .await;
    assert_eq!(
        (
            claude.host.thread_settings(STORED),
            claude.launches().len(),
            claude
                .input()
                .iter()
                .any(|line| line.contains(r#""subtype":"rename_session""#)),
        ),
        (None, 1, true)
    );
}

#[tokio::test]
async fn renaming_a_chat_the_user_then_opens_keeps_its_process() {
    let claude = FakeClaude::new();
    claude.store_session(STORED);
    let renaming = claude.host.borrow(STORED).expect("held for a request");
    claude
        .host
        .resume_thread(
            STORED,
            ThreadSettings {
                permission_mode: Some(crate::PermissionMode::BypassPermissions),
                ..ThreadSettings::default()
            },
            claude.cwd(),
        )
        .await
        .expect("resume");
    drop(renaming);

    let settings = claude
        .host
        .thread_settings(STORED)
        .expect("session still open");
    assert_eq!(settings.permission_mode, None);
    claude.host.shutdown().await;
}

#[tokio::test]
async fn shutting_down_waits_for_every_process_to_exit() {
    let mut claude = FakeClaude::new();
    let first = start(&claude).await;
    let second = start(&claude).await;
    send(&claude, &first, "hello").await;
    send(&claude, &second, "HOLD").await;
    claude.events_until("turn completed Completed").await;
    // A session closed earlier may still be exiting when Azel quits.
    claude.host.close(&first).await;

    claude.host.shutdown().await;
    assert_eq!((claude.launches().len(), claude.exits()), (2, 2));
}

#[tokio::test]
async fn deleting_a_session_removes_what_claude_code_stored() {
    let mut claude = FakeClaude::new();
    let id = start(&claude).await;
    send(&claude, &id, "hello").await;
    claude.events_until("status Idle").await;
    assert!(claude.transcript(&id).exists());

    claude.host.delete(&id).await.expect("delete");
    // The process has exited by now, so nothing writes the transcript back.
    assert_eq!(
        (claude.exits(), claude.transcript(&id).exists()),
        (1, false)
    );
}
