use super::*;
use pretty_assertions::assert_eq;

#[cfg(unix)]
mod with_claude {
    use super::super::super::test_support::FakeClaude;
    use super::super::super::test_support::text;
    use crate::ThreadSettings;
    use crate::Workspace;
    use pretty_assertions::assert_eq;

    const STORED: &str = "0b7f4f0e-6a56-4a5e-9d0c-3f1f6f7a1c11";

    #[tokio::test]
    async fn a_session_keeps_its_extra_project_roots() {
        let mut claude = FakeClaude::new();
        let docs = claude.dir(/*name*/ "docs");
        let moved = claude.dir(/*name*/ "moved");
        let workspace = Workspace::new(claude.cwd()).with_additional_dirs([
            docs.clone(),
            claude.cwd(),
            docs.clone(),
            moved.clone(),
        ]);
        let opened = claude
            .host
            .start_thread(workspace, ThreadSettings::default())
            .await
            .expect("start");
        let id = opened.thread.id;
        claude
            .host
            .start_turn(
                &id,
                text("hello"),
                "client".to_string(),
                ThreadSettings::default(),
            )
            .await
            .expect("turn starts");
        claude.events_until("status Idle").await;
        claude.host.shutdown().await;

        // Another window, later: the roots come back with the session, and
        // one that has since been moved does not stop it from starting.
        std::fs::remove_dir(moved.as_path()).expect("remove folder");
        let (later, mut later_events) = crate::ClaudeHost::with_setup(
            &claude.azel_home(),
            super::super::super::Setup {
                home: Some(azel_claude_code::ClaudeHome::at(
                    claude.transcript(&id).ancestors().nth(3).expect("home"),
                )),
                claude_path: claude.host.inner.claude_path.clone(),
                timing: Default::default(),
            },
        );
        assert_eq!(
            later.additional_dirs(&id),
            vec![docs.clone(), moved.clone()]
        );
        later
            .resume_thread(&id, ThreadSettings::default(), claude.cwd())
            .await
            .expect("resume");
        later
            .start_turn(
                &id,
                text("again"),
                "client".to_string(),
                ThreadSettings::default(),
            )
            .await
            .expect("turn starts");
        later.shutdown().await;
        // The user is told which root the session went on without.
        let mut warnings = Vec::new();
        while let Ok(event) = later_events.try_recv() {
            if let crate::HostEvent::Notification(notification) = event
                && let codex_app_server_protocol::ServerNotification::Warning(warning) =
                    *notification
            {
                warnings.push((warning.thread_id, warning.message));
            }
        }
        assert_eq!(
            warnings,
            vec![(
                Some(id.clone()),
                format!(
                    "Claude Code is starting without access to {}: not a directory anymore.",
                    moved.as_path().display()
                )
            )]
        );

        let add_dirs = |launch: &String| {
            let flags: Vec<&str> = launch.split(' ').collect();
            flags
                .windows(2)
                .filter(|pair| pair[0] == "--add-dir")
                .map(|pair| pair[1].to_string())
                .collect::<Vec<_>>()
        };
        let launches = claude.launches();
        let docs = docs.as_path().display().to_string();
        let moved = moved.as_path().display().to_string();
        assert_eq!(
            (
                launches.len(),
                add_dirs(&launches[0]),
                add_dirs(&launches[1])
            ),
            (2, vec![docs.clone(), moved], vec![docs])
        );
    }

    #[tokio::test]
    async fn a_side_chat_leaves_nothing_behind() {
        let mut claude = FakeClaude::new();
        claude.store_session(STORED);
        let side = claude
            .host
            .fork_side_thread(STORED, ThreadSettings::default(), claude.cwd())
            .await
            .expect("fork");
        let id = side.thread.id.clone();
        assert_eq!(
            (
                side.thread.ephemeral,
                side.turns.len(),
                claude.host.owns(&id)
            ),
            (true, 1, true)
        );

        claude
            .host
            .start_turn(
                &id,
                text("a side question"),
                "client".to_string(),
                ThreadSettings::default(),
            )
            .await
            .expect("turn starts");
        claude.events_until("status Idle").await;

        // While open, the side chat reads back the copied history and its own turn.
        let read = claude
            .host
            .read_thread(&id, claude.cwd())
            .await
            .expect("read");
        let launch = claude.launches().remove(0);
        assert_eq!(
            (
                read.thread.ephemeral,
                read.turns.len(),
                read.turns[1].items.len(),
                launch.contains(&format!("--resume {STORED} --session-id {id}")),
                launch.contains("--fork-session --no-session-persistence"),
                claude.transcript(&id).exists(),
            ),
            (true, 2, 2, true, true, false)
        );
        let listed = claude
            .host
            .list_threads(/*archived*/ false, /*search*/ None, claude.cwd())
            .await
            .expect("list");
        assert_eq!(
            listed
                .iter()
                .map(|thread| thread.id.as_str())
                .collect::<Vec<_>>(),
            vec![STORED]
        );

        claude.host.close(&id).await;
        assert!(!claude.host.owns(&id));
        claude.host.shutdown().await;
    }

    #[tokio::test]
    async fn a_fork_works_where_its_source_does() {
        let claude = FakeClaude::new();
        let docs = claude.dir(/*name*/ "docs");
        let opened = claude
            .host
            .start_thread(
                Workspace::new(claude.cwd()).with_additional_dirs([docs.clone()]),
                ThreadSettings {
                    permission_mode: Some(crate::PermissionMode::AcceptEdits),
                    ..ThreadSettings::default()
                },
            )
            .await
            .expect("start");
        let fork = claude
            .host
            .fork_thread(&opened.thread.id, ThreadSettings::default(), claude.cwd())
            .await
            .expect("fork");
        assert_eq!(
            (
                claude.host.additional_dirs(&fork.thread.id),
                claude
                    .host
                    .thread_settings(&fork.thread.id)
                    .and_then(|settings| settings.permission_mode),
                fork.thread.ephemeral,
            ),
            (vec![docs], Some(crate::PermissionMode::AcceptEdits), false)
        );
        claude.host.shutdown().await;
    }
}

#[tokio::test]
async fn a_fork_before_a_turn_ends_at_the_reply_before_its_prompt() {
    let dir = tempfile::tempdir().expect("temp dir");
    let transcript = dir.path().join("session.jsonl");
    let records = [
        r#"{"type":"user","uuid":"prompt-1","message":{"content":"Remember APPLE"}}"#,
        r#"{"type":"assistant","uuid":"reply-1","message":{"content":[{"type":"text","text":"OK"}]}}"#,
        r#"{"type":"assistant","uuid":"side-1","isSidechain":true,"message":{"content":[]}}"#,
        r#"{"type":"user","uuid":"prompt-2","message":{"content":"Remember BANANA"}}"#,
        r#"{"type":"assistant","uuid":"reply-2","message":{"content":[{"type":"text","text":"OK"}]}}"#,
    ];
    std::fs::write(&transcript, records.join("\n")).expect("write transcript");

    assert_eq!(
        last_reply_before(&transcript, "prompt-2")
            .await
            .expect("found"),
        Some("reply-1".to_string())
    );
    assert_eq!(
        last_reply_before(&transcript, "prompt-1")
            .await
            .expect("found"),
        None
    );
    assert!(last_reply_before(&transcript, "missing").await.is_err());
}
