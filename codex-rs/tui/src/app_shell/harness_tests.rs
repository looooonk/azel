//! Snapshots of the Claude Code harness in the shell: the toolbar, the
//! harness menu, the permission controls, the background-task hint, and the
//! mixed session list.

use super::*;
use crate::app_shell::composer_toolbar::ComposerControl;
use crate::app_shell::status_surface_items::StatusLineItem;
use crate::harness::ClaudePermissionMode;
use crate::harness::ClaudeSessionSettings;
use crate::harness::Harness;
use pretty_assertions::assert_eq;

fn claude_shell() -> ShellState {
    let mut shell = ShellState::snapshot_fixture();
    shell.model_provider_id = azel_claude_bridge::CLAUDE_PROVIDER_ID.to_string();
    shell.claude = Some(ClaudeSessionSettings {
        permission_mode: ClaudePermissionMode::AcceptEdits,
    });
    shell.settings.set_harness(Harness::ClaudeCode);
    shell.model = "haiku".to_string();
    shell
}

fn claude_mode(shell: &ShellState) -> Option<ClaudePermissionMode> {
    shell.claude.map(|claude| claude.permission_mode)
}

async fn press(shell: &mut ShellState, backend: &RecordingBackend, keys: &[KeyCode]) {
    for &key in keys {
        shell
            .handle_selector_key(KeyEvent::new(key, KeyModifiers::NONE), &mut backend.clone())
            .await
            .expect("selector key");
    }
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

#[test]
fn the_settings_tab_lists_claude_code_permission_modes() {
    let mut shell = claude_shell();
    shell.dashboard_visible = true;
    shell.set_dashboard_route(DashboardRoute::Settings);
    insta::assert_snapshot!(
        "claude_session_settings_permissions",
        render_shell(
            &shell,
            Rect::new(
                /*x*/ 0, /*y*/ 0, /*width*/ 120, /*height*/ 24
            )
        )
    );
}

#[tokio::test]
async fn the_settings_tab_saves_a_claude_code_permission_mode() {
    let mut shell = claude_shell();
    let backend = RecordingBackend::default();
    shell.dashboard_visible = true;
    shell.set_dashboard_route(DashboardRoute::Settings);
    shell
        .settings
        .focus_action(SettingsAction::ClaudePermission(ClaudePermissionMode::Plan));

    shell
        .activate_selected_setting(&mut backend.clone())
        .await
        .expect("save starts");
    complete_backend_actions(&mut shell, &backend).await;

    assert_eq!(claude_mode(&shell), Some(ClaudePermissionMode::Plan));
}

#[tokio::test]
async fn the_permission_menu_shows_a_claude_code_mode_once_it_is_saved() {
    let mut shell = claude_shell();
    let backend = RecordingBackend::default();
    shell.open_composer_picker(ComposerControl::Permissions);

    press(&mut shell, &backend, &[KeyCode::Up, KeyCode::Enter]).await;
    assert_eq!(
        (claude_mode(&shell), shell.selector.is_some()),
        (Some(ClaudePermissionMode::AcceptEdits), true)
    );
    complete_backend_actions(&mut shell, &backend).await;

    assert_eq!(
        (claude_mode(&shell), shell.selector.is_some()),
        (Some(ClaudePermissionMode::Ask), false)
    );
}

#[tokio::test]
async fn a_refused_claude_code_mode_keeps_the_current_one_and_shows_why() {
    let mut shell = claude_shell();
    let backend = RecordingBackend::default();
    backend.fail_next_thread_settings_update("Claude Code refused the mode");
    shell.open_composer_picker(ComposerControl::Permissions);

    press(&mut shell, &backend, &[KeyCode::Down, KeyCode::Enter]).await;
    complete_backend_actions(&mut shell, &backend).await;

    assert_eq!(claude_mode(&shell), Some(ClaudePermissionMode::AcceptEdits));
    insta::assert_snapshot!(
        "claude_permission_menu_save_failed",
        render_shell(
            &shell,
            Rect::new(
                /*x*/ 0, /*y*/ 0, /*width*/ 120, /*height*/ 24
            )
        )
    );
}

#[test]
fn the_status_line_names_the_claude_code_permission_mode() {
    let shell = claude_shell();
    assert_eq!(
        (
            shell.status_surface_value(StatusLineItem::ApprovalMode),
            shell.status_surface_value(StatusLineItem::Permissions),
        ),
        (
            Some("✎ Accept edits".to_string()),
            Some("acceptEdits".to_string())
        )
    );
}
