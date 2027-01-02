use super::*;
use codex_app_server_protocol::RequestId;
use codex_app_server_protocol::ServerRequest;
use codex_app_server_protocol::ToolRequestUserInputOption;
use codex_app_server_protocol::ToolRequestUserInputParams;
use codex_app_server_protocol::ToolRequestUserInputQuestion;
use pretty_assertions::assert_eq;

fn held(code: KeyCode, modifiers: KeyModifiers) -> KeyEvent {
    KeyEvent::new_with_kind(code, modifiers, KeyEventKind::Repeat)
}

/// The keymap contexts a surface uses, and whether held text keys keep typing into it.
fn input_policy(shell: &ShellState) -> (KeymapContextSet, bool) {
    (
        shell.keybinding_contexts(),
        shell.accepts_repeat(held(KeyCode::Char('x'), KeyModifiers::NONE)),
    )
}

fn list() -> KeymapContextSet {
    KeymapContextSet::new(KeymapContext::List)
}

fn text_field() -> KeymapContextSet {
    KeymapContextSet::new(KeymapContext::Editor).with(KeymapContext::List)
}

#[test]
fn held_keys_repeat_text_and_navigation_but_never_actions() {
    let shell = ShellState::snapshot_fixture();
    for (code, modifiers) in [
        (KeyCode::Char('x'), KeyModifiers::NONE),
        (KeyCode::Char('X'), KeyModifiers::SHIFT),
        (KeyCode::Char('\u{007f}'), KeyModifiers::CONTROL),
        (KeyCode::Backspace, KeyModifiers::ALT),
        (KeyCode::Up, KeyModifiers::ALT),
        (KeyCode::PageDown, KeyModifiers::NONE),
    ] {
        assert!(shell.accepts_repeat(held(code, modifiers)), "{code:?}");
    }
    for (code, modifiers) in [
        (KeyCode::Char('d'), KeyModifiers::CONTROL),
        (KeyCode::Char('m'), KeyModifiers::ALT),
        (KeyCode::Char('\u{0001}'), KeyModifiers::NONE),
        (KeyCode::Enter, KeyModifiers::NONE),
        (KeyCode::Esc, KeyModifiers::NONE),
        (KeyCode::Tab, KeyModifiers::NONE),
        (KeyCode::F(1), KeyModifiers::NONE),
    ] {
        assert!(!shell.accepts_repeat(held(code, modifiers)), "{code:?}");
    }
}

#[test]
fn overlays_use_text_bindings_only_while_they_read_text() {
    let mut palette = ShellState::snapshot_fixture();
    palette.open_command_palette();
    assert_eq!(input_policy(&palette), (list(), false));

    let mut find = ShellState::snapshot_fixture();
    find.open_transcript_find("");
    assert_eq!(input_policy(&find), (text_field(), true));
}

#[test]
fn question_choices_accept_held_text_before_the_answer_editor_opens() {
    let mut shell = ShellState::snapshot_fixture();
    shell.pending_user_input =
        PendingUserInput::from_request(&ServerRequest::ToolRequestUserInput {
            request_id: RequestId::Integer(1),
            params: ToolRequestUserInputParams {
                is_blocking: true,
                thread_id: shell.thread_id.to_string(),
                turn_id: "turn-1".to_string(),
                item_id: "item-1".to_string(),
                questions: vec![ToolRequestUserInputQuestion {
                    id: "environment".to_string(),
                    header: "Environment".to_string(),
                    question: "Which environment?".to_string(),
                    is_other: true,
                    is_secret: false,
                    options: Some(vec![ToolRequestUserInputOption {
                        label: "Staging".to_string(),
                        description: "Use the staging service".to_string(),
                    }]),
                }],
                auto_resolution_ms: None,
            },
        });
    assert_eq!(input_policy(&shell), (list(), true));

    shell
        .pending_user_input
        .as_mut()
        .expect("the request should open a question")
        .select(/*index*/ 1);
    assert_eq!(
        input_policy(&shell),
        (KeymapContextSet::answer_editor(), true)
    );
}

#[test]
fn dashboard_panes_use_text_bindings_only_while_they_read_text() {
    let mut sessions = ShellState::snapshot_fixture();
    sessions.dashboard_route = DashboardRoute::Sessions;
    sessions.session_list.focused = true;
    assert_eq!(input_policy(&sessions), (list(), false));
    sessions.session_list.start_search();
    assert_eq!(input_policy(&sessions), (text_field(), true));
    sessions.session_list.stop_search();
    sessions.session_list.start_rename();
    assert_eq!(input_policy(&sessions), (text_field(), true));

    let mut settings = ShellState::snapshot_fixture();
    settings.dashboard_route = DashboardRoute::Settings;
    settings.settings.focused = true;
    assert_eq!(input_policy(&settings), (list(), false));
    settings.settings.start_theme_edit(String::new());
    assert_eq!(input_policy(&settings), (text_field(), true));

    // An edit on a route that is no longer shown must not receive text.
    settings.dashboard_route = DashboardRoute::Status;
    assert_eq!(input_policy(&settings), (list(), false));
}
