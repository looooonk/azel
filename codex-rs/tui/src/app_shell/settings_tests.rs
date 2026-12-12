use super::*;
use pretty_assertions::assert_eq;

#[test]
fn a_harness_switch_moves_a_permission_selection_to_the_new_list() {
    let mut settings = SettingsState::default();
    settings.focus_action(SettingsAction::PermissionMode(PermissionMode::FullAccess));
    settings.set_harness(Harness::ClaudeCode);
    let on_claude = settings.selected_action();
    settings.set_harness(Harness::Codex);
    let back_on_codex = settings.selected_action();
    settings.focus_action(SettingsAction::Theme);
    settings.set_harness(Harness::ClaudeCode);

    assert_eq!(
        (on_claude, back_on_codex, settings.selected_action()),
        (
            SettingsAction::HarnessPermission(HarnessPermissionMode::Ask),
            SettingsAction::PermissionMode(PermissionMode::Ask),
            SettingsAction::Theme,
        )
    );
}

#[test]
fn hit_testing_skips_the_editor_and_feedback_before_later_actions() {
    let mut settings = SettingsState::default();
    settings.start_theme_edit("missing".to_owned());
    settings.set_error("Unknown theme");
    let start = *settings.selected_line_range().start();

    assert_eq!(
        (start..=start + 3)
            .map(|line| settings.action_at_line(line))
            .collect::<Vec<_>>(),
        vec![
            Some(SettingsAction::Theme),
            None,
            None,
            Some(SettingsAction::Animations)
        ]
    );
}

#[test]
fn enabling_without_a_compatible_terminal_never_persists_the_experiment() {
    let mut shell = ShellState::snapshot_fixture();
    let home = tempfile::tempdir().unwrap();
    shell.codex_home = home.path().into();
    shell.toggle_graphical_math(Some(crate::equations::CellSize {
        width: 8,
        height: 16,
    }));
    assert!(!shell.graphics.borrow().enabled());
    assert!(!shell.equation_preference().exists());
    assert!(shell.settings.feedback.is_some());
}

#[test]
fn enabling_with_a_confirmed_protocol_checks_and_persists_the_setting() {
    let mut shell = ShellState::snapshot_fixture();
    let home = tempfile::tempdir().unwrap();
    shell.codex_home = home.path().into();
    shell.graphics.get_mut().configure(
        crate::tui::FrameRequester::test_dummy(),
        Some(crate::pets::ImageProtocol::Kitty),
    );
    let cell = Some(crate::equations::CellSize {
        width: 8,
        height: 16,
    });
    shell.toggle_graphical_math(cell);
    assert!(shell.equation_preference().is_file());
    assert_eq!(shell.settings.feedback, None);
    let row = setting_row(
        SettingsAction::GraphicalMath,
        /*selected*/ true,
        &shell,
    )
    .to_string();
    insta::assert_snapshot!(row, @"› ● Render LaTeX as images");
    shell.toggle_graphical_math(cell);
    assert!(!shell.equation_preference().exists());
    assert!(!shell.graphics.get_mut().enabled());
}

#[test]
fn disabling_titles_persists_and_reenabling_restores_the_default() {
    let mut shell = ShellState::snapshot_fixture();
    let home = tempfile::tempdir().unwrap();
    shell.codex_home = home.path().into();
    shell.toggle_titles();
    assert!(shell.title_preference().exists());
    assert!(shell.settings.titles_disabled);
    shell.toggle_titles();
    assert!(!shell.title_preference().exists());
    assert!(!shell.settings.titles_disabled);
}
