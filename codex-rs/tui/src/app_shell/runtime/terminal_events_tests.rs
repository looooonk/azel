use super::*;
use pretty_assertions::assert_eq;

#[test]
fn only_pressed_escape_and_ctrl_c_cancel_a_wait_or_leave_the_size_warning() {
    let ctrl_shift = KeyModifiers::CONTROL | KeyModifiers::SHIFT;
    for (code, modifiers, kind, expected) in [
        (
            KeyCode::Esc,
            KeyModifiers::NONE,
            KeyEventKind::Press,
            (true, true),
        ),
        (
            KeyCode::Char('c'),
            KeyModifiers::CONTROL,
            KeyEventKind::Press,
            (true, true),
        ),
        // The shell may bind this to something else while a chat switch waits.
        (
            KeyCode::Char('c'),
            ctrl_shift,
            KeyEventKind::Press,
            (false, true),
        ),
        (
            KeyCode::Char('c'),
            KeyModifiers::NONE,
            KeyEventKind::Press,
            (false, false),
        ),
        (
            KeyCode::Esc,
            KeyModifiers::NONE,
            KeyEventKind::Release,
            (false, false),
        ),
    ] {
        let key = KeyEvent::new_with_kind(code, modifiers, kind);
        assert_eq!(
            (cancels_handoff(key), leaves_size_warning(key)),
            expected,
            "{key:?}"
        );
    }
}
