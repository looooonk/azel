//! Snapshots of the Claude Code harness in the shell: the toolbar, the
//! harness menu, the background-task hint, and the mixed session list.

use super::*;
use crate::harness::ClaudePermissionMode;
use crate::harness::ClaudeSessionSettings;
use pretty_assertions::assert_eq;

fn claude_shell() -> ShellState {
    let mut shell = ShellState::snapshot_fixture();
    shell.model_provider_id = azel_claude_bridge::CLAUDE_PROVIDER_ID.to_string();
    shell.claude = Some(ClaudeSessionSettings {
        permission_mode: ClaudePermissionMode::AcceptEdits,
    });
    shell.model = "haiku".to_string();
    shell
}

#[test]
fn a_started_claude_session_shows_its_fixed_harness_and_permission_mode() {
    let shell = claude_shell();
    assert!(shell.harness_locked());
    insta::assert_snapshot!(
        "claude_session_toolbar",
        render_shell(
            &shell,
            Rect::new(
                /*x*/ 0, /*y*/ 0, /*width*/ 120, /*height*/ 24
            )
        )
    );
}

#[test]
fn a_new_session_offers_both_harnesses() {
    let mut shell = ShellState::snapshot_fixture();
    shell.transcript.clear();
    shell.active_turn_id = None;
    assert!(!shell.harness_locked());
    shell.open_harness_picker();
    insta::assert_snapshot!(
        "harness_picker_menu",
        render_shell(
            &shell,
            Rect::new(
                /*x*/ 0, /*y*/ 0, /*width*/ 120, /*height*/ 24
            )
        )
    );
}

#[test]
fn a_started_session_explains_why_the_harness_is_fixed() {
    let mut shell = claude_shell();
    shell.open_harness_picker();
    assert_eq!(
        (shell.selector.is_none(), shell.input_hint.as_deref()),
        (
            true,
            Some("This session runs on Claude Code · /new to start one on another harness")
        )
    );
}

#[test]
fn the_composer_border_names_what_claude_code_waits_on() {
    let mut shell = claude_shell();
    shell.claude_tasks = vec![azel_claude_bridge::BackgroundTask {
        task_id: "b1".to_string(),
        kind: azel_claude_bridge::TaskKind::Monitor,
        description: "Wait for the CI run to finish".to_string(),
        status: azel_claude_bridge::TaskStatus::Running,
        backgrounded: true,
        started_at_ms: 0,
        ended_at_ms: None,
        tool_use_id: Some("toolu_1".to_string()),
    }];
    assert_eq!(
        shell.background_task_hint().as_deref(),
        Some("⧗ Wait for the CI run to finish · /ps")
    );
    insta::assert_snapshot!(
        "claude_session_waiting_on_background_work",
        render_shell(
            &shell,
            Rect::new(
                /*x*/ 0, /*y*/ 0, /*width*/ 120, /*height*/ 24
            )
        )
    );
}

#[tokio::test]
async fn the_session_list_marks_each_sessions_harness() {
    let mut claude = thread_fixture(
        ThreadId::new(),
        Some("Claude Code review"),
        "check the diff",
    );
    claude.model_provider = azel_claude_bridge::CLAUDE_PROVIDER_ID.to_string();
    claude.recency_at = Some(1_900_000_200);
    let codex = thread_fixture(ThreadId::new(), Some("Codex refactor"), "split the module");
    let mut shell = ShellState::snapshot_fixture();
    shell.dashboard_visible = true;
    shell.set_dashboard_route(DashboardRoute::Sessions);
    let backend = RecordingBackend::with_threads(vec![claude, codex]);
    refresh_session_list(&mut shell, &backend).await;
    assert!(shell.session_list.shows_harnesses());
    insta::assert_snapshot!(
        "mixed_harness_session_list",
        render_shell(
            &shell,
            Rect::new(
                /*x*/ 0, /*y*/ 0, /*width*/ 120, /*height*/ 24
            )
        )
    );
}
