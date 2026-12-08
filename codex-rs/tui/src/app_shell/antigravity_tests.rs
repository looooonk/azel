//! The Antigravity harness in the shell: its toolbar, its permission
//! controls, and the settings it reports back.

use super::*;
use crate::app_shell::composer_toolbar::ComposerControl;
use crate::harness::BridgedSession;
use crate::harness::Harness;
use crate::harness::HarnessPermissionMode;
use azel_antigravity_bridge::ANTIGRAVITY_PROVIDER_ID;
use azel_antigravity_bridge::AntigravitySettings;
use codex_protocol::openai_models::ReasoningEffort;
use pretty_assertions::assert_eq;

fn antigravity_shell() -> ShellState {
    let mut shell = ShellState::snapshot_fixture();
    shell.model_provider_id = ANTIGRAVITY_PROVIDER_ID.to_string();
    shell.bridged = Some(BridgedSession {
        permission_mode: HarnessPermissionMode::Ask,
    });
    shell.settings.set_harness(Harness::Antigravity);
    shell.model = "gemini-4-hydrogen".to_string();
    shell.reasoning_effort = Some(ReasoningEffort::Medium);
    shell
}

fn render(shell: &ShellState) -> String {
    render_shell(
        shell,
        Rect::new(
            /*x*/ 0, /*y*/ 0, /*width*/ 120, /*height*/ 24,
        ),
    )
}

#[test]
fn a_started_antigravity_session_shows_its_harness_and_permission_mode() {
    let mut shell = antigravity_shell();
    shell.dashboard_visible = false;
    assert_eq!(shell.harness(), Harness::Antigravity);
    insta::assert_snapshot!("antigravity_session_toolbar", render(&shell));
}

#[test]
fn the_antigravity_permission_menu_has_no_full_access_mode() {
    let mut shell = antigravity_shell();
    shell.dashboard_visible = false;
    shell.open_composer_picker(ComposerControl::Permissions);
    insta::assert_snapshot!("antigravity_permission_menu", render(&shell));
}

#[test]
fn the_settings_tab_lists_antigravity_permission_modes() {
    let mut shell = antigravity_shell();
    shell.dashboard_visible = true;
    shell.set_dashboard_route(DashboardRoute::Settings);
    insta::assert_snapshot!("antigravity_session_settings_permissions", render(&shell));
}

#[test]
fn the_shell_shows_the_settings_antigravity_accepted() {
    let mut shell = antigravity_shell();
    let accepted = AntigravitySettings {
        model: Some("gemini-4-neon".to_string()),
        thought_level: Some("high".to_string()),
        mode: Some("plan".to_string()),
    };

    assert!(shell.adopt_antigravity_settings(&accepted));
    assert_eq!(
        (
            shell.model.as_str(),
            shell.reasoning_effort.clone(),
            shell.bridged.map(|bridged| bridged.permission_mode),
        ),
        (
            "gemini-4-neon",
            Some(ReasoningEffort::High),
            Some(HarnessPermissionMode::Plan),
        )
    );
    assert!(!shell.adopt_antigravity_settings(&accepted));
}

#[test]
fn unknown_antigravity_settings_leave_the_shell_as_it_was() {
    let mut shell = antigravity_shell();
    let unknown = AntigravitySettings {
        model: None,
        thought_level: Some("galactic".to_string()),
        mode: Some("yolo".to_string()),
    };

    assert!(!shell.adopt_antigravity_settings(&unknown));
    assert_eq!(
        (
            shell.model.as_str(),
            shell.reasoning_effort.clone(),
            shell.bridged.map(|bridged| bridged.permission_mode),
        ),
        (
            "gemini-4-hydrogen",
            Some(ReasoningEffort::Medium),
            Some(HarnessPermissionMode::Ask),
        )
    );
}

#[tokio::test]
async fn the_session_list_marks_antigravity_conversations() {
    let mut antigravity = thread_fixture(
        ThreadId::new(),
        Some("Antigravity parser fix"),
        "fix the parser",
    );
    antigravity.model_provider = ANTIGRAVITY_PROVIDER_ID.to_string();
    antigravity.recency_at = Some(1_900_000_200);
    let codex = thread_fixture(ThreadId::new(), Some("Codex refactor"), "split the module");
    let mut shell = ShellState::snapshot_fixture();
    shell.dashboard_visible = true;
    shell.set_dashboard_route(DashboardRoute::Sessions);
    let backend = RecordingBackend::with_threads(vec![antigravity, codex]);
    refresh_session_list(&mut shell, &backend).await;
    insta::assert_snapshot!("antigravity_session_list", render(&shell));
}
