// The stand-in `claude` is a shell script.
#![cfg(unix)]

use super::super::test_support::Fake;
use super::super::test_support::FakeClaude;
use super::super::test_support::text;
use crate::ThreadSettings;
use pretty_assertions::assert_eq;
use std::path::PathBuf;

const STORED: &str = "0b7f4f0e-6a56-4a5e-9d0c-3f1f6f7a1c11";
const OTHER: &str = "5c2f0d7e-1b1a-4c1e-8a57-0d2a6b9f3e21";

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

/// Opens a side chat of a stored session and sends it `message`, which has
/// Claude Code keep a folder for the chat. Returns the chat's ID, that
/// folder, and everything else in the Claude home, none of which is the
/// chat's: what the session it copies and another session keep, the
/// project's own files, a link, and a folder named like the chat's in
/// another project.
async fn side_chat(claude: &FakeClaude, message: &str) -> (String, PathBuf, Vec<PathBuf>) {
    claude.store_session(STORED);
    let project = claude.home().join("projects/p");
    for kept in [
        format!("{STORED}/subagents/agent-a.meta.json"),
        format!("{OTHER}/subagents/agent-b.meta.json"),
        "memory/MEMORY.md".to_string(),
    ] {
        let kept = project.join(kept);
        std::fs::create_dir_all(kept.parent().expect("folder")).expect("create folder");
        std::fs::write(kept, "{}").expect("write file");
    }
    let side = claude
        .host
        .fork_side_thread(STORED, ThreadSettings::default(), claude.cwd())
        .await
        .expect("fork");
    let id = side.thread.id;
    let elsewhere = claude.home().join("projects/q").join(&id);
    std::fs::create_dir_all(elsewhere.join("subagents")).expect("create folder");
    std::os::unix::fs::symlink(&elsewhere, project.join("link")).expect("link");
    let others = claude.home_entries();

    send(claude, &id, message).await;
    let folder = project.join(&id);
    claude
        .until("Claude Code keeps a folder for the side chat", |_| {
            folder.join("subagents/agent-first.meta.json").exists()
        })
        .await;
    (id, folder, others)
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
async fn a_desktop_client_releases_only_saved_idle_sessions() {
    let mut claude = FakeClaude::new();
    let id = start(&claude).await;
    assert!(!claude.host.release_idle(&id));
    claude.store_session(&id);
    send(&claude, &id, "HOLD").await;
    assert!(!claude.host.release_idle(&id));
    claude.host.interrupt(&id).await.expect("interrupt");
    claude.events_until("status Idle").await;
    assert!(claude.host.release_idle(&id));
    claude
        .until("the released process exits", |claude| claude.exits() == 1)
        .await;
    assert!(claude.host.has_saved_session(&id));
    assert!(claude.host.thread_settings(&id).is_none());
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

#[tokio::test]
async fn shutdown_joins_a_session_that_is_still_handshaking() {
    let claude = FakeClaude::with(Fake {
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
    let turn = tokio::spawn(async move {
        host.start_turn(
            STORED,
            text("hello"),
            "client".to_string(),
            ThreadSettings::default(),
        )
        .await
    });
    claude
        .until("the session is starting", |claude| {
            !claude.launches().is_empty()
        })
        .await;
    claude.host.shutdown().await;
    assert_eq!(claude.exits(), 1);
    assert!(turn.await.expect("turn task").is_err());
}

#[tokio::test]
async fn closing_a_side_chat_removes_only_the_folder_claude_code_kept_for_it() {
    let mut claude = FakeClaude::new();
    let (id, folder, others) = side_chat(&claude, "hello").await;
    claude.events_until("status Idle").await;

    claude.host.close(&id).await;
    // The process adds to the folder as it exits, so the folder goes after.
    claude
        .until("the side chat's folder is gone", |claude| {
            claude.exits() == 1 && !folder.exists()
        })
        .await;
    assert_eq!(claude.home_entries(), others);
}

#[tokio::test]
async fn a_side_chat_opened_before_its_parent_is_saved_cleans_up_after_parent_deletion() {
    let mut claude = FakeClaude::new();
    let parent = start(&claude).await;
    let side = claude
        .host
        .fork_side_thread(&parent, ThreadSettings::default(), claude.cwd())
        .await
        .expect("fork before the parent's first turn is written");

    send(&claude, &parent, "hello").await;
    claude.events_until("status Idle").await;
    let id = &side.thread.id;
    send(&claude, id, "delegate").await;
    claude.events_until("status Idle").await;
    let folder = claude.home().join("projects/p").join(id);
    assert!(folder.join("subagents/agent-first.meta.json").is_file());
    claude.host.delete(&parent).await.expect("delete parent");
    claude.host.close(id).await;
    claude.host.shutdown().await;
    assert!(!folder.exists());
}

#[tokio::test]
async fn a_side_chat_closed_during_a_turn_keeps_its_folder_until_the_turn_ends() {
    let mut claude = FakeClaude::new();
    let (id, folder, others) = side_chat(&claude, "HOLD").await;
    claude.events_until("status Active").await;

    claude.host.close(&id).await;
    assert_eq!((claude.exits(), folder.exists()), (0, true));

    claude.host.interrupt(&id).await.expect("interrupt");
    claude
        .until("the side chat's folder is gone", |claude| {
            claude.exits() == 1 && !folder.exists()
        })
        .await;
    assert_eq!(claude.home_entries(), others);
}

#[tokio::test]
async fn shutting_down_removes_the_folder_of_an_open_side_chat() {
    let mut claude = FakeClaude::new();
    let (_, _, others) = side_chat(&claude, "hello").await;
    claude.events_until("status Idle").await;

    claude.host.shutdown().await;
    assert_eq!((claude.exits(), claude.home_entries()), (1, others));
}

#[tokio::test]
async fn deleting_a_side_chat_removes_the_folder_claude_code_kept_for_it() {
    let mut claude = FakeClaude::new();
    let (id, _, others) = side_chat(&claude, "hello").await;
    claude.events_until("status Idle").await;

    claude.host.delete(&id).await.expect("delete");
    assert_eq!((claude.exits(), claude.home_entries()), (1, others));
}

#[tokio::test]
async fn title_request_is_ephemeral_runs_once_and_does_not_add_a_chat_turn() {
    let mut claude = FakeClaude::new();
    let id = start(&claude).await;
    send(&claude, &id, "hello").await;
    claude.events_until("status Idle").await;
    let task = claude
        .host
        .start_automatic_title(&id, "hello", Some("eng"))
        .unwrap();
    assert!(
        claude
            .host
            .start_automatic_title(&id, "duplicate", None)
            .is_none()
    );
    task.await.unwrap();
    let events = claude.events_until("ThreadNameUpdated").await;
    assert_eq!(events.len(), 1);
    let launches = claude.launches();
    assert_eq!(launches.len(), 2);
    assert!(launches[1].contains("--no-session-persistence"));
    assert!(launches[1].contains("--tools  --strict-mcp-config"));
    assert!(
        claude
            .input()
            .iter()
            .any(|line| line.contains("title in English"))
    );
    assert_eq!(
        std::fs::read_to_string(claude.transcript(&id))
            .unwrap()
            .lines()
            .count(),
        1
    );
    claude.host.shutdown().await;
}

#[tokio::test]
async fn automatic_title_is_closed_for_resumes_forks_and_manual_renames() {
    use crate::live::TitleState;
    let claude = FakeClaude::new();
    claude.store_session(STORED);
    claude
        .host
        .resume_thread(STORED, ThreadSettings::default(), claude.cwd())
        .await
        .unwrap();
    let fork = claude
        .host
        .fork_thread(STORED, ThreadSettings::default(), claude.cwd())
        .await
        .unwrap();
    let named = start(&claude).await;
    let pending = claude
        .host
        .start_automatic_title(&named, "pending", None)
        .unwrap();
    claude
        .host
        .rename(&named, "My title".to_string())
        .await
        .unwrap();
    pending.await.unwrap();
    for id in [STORED, &fork.thread.id, &named] {
        assert!(
            claude
                .host
                .start_automatic_title(id, "skip this", None)
                .is_none()
        );
        assert!(*claude.host.live(id).unwrap().title.lock().await == TitleState::Closed);
    }
    claude.host.shutdown().await;
}
