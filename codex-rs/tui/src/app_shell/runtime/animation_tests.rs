use super::*;
use pretty_assertions::assert_eq;

/// An idle shell with no conversation, which shows the start logo.
fn start_screen() -> ShellState {
    let mut shell = ShellState::snapshot_fixture();
    shell.clear_visible_transcript();
    shell
}

/// A shell with a turn that is writing its answer, so only its session row spins.
fn answering() -> ShellState {
    let mut shell = ShellState::snapshot_fixture();
    shell.active_turn_id = Some("turn".to_string());
    shell.status = "responding".to_string();
    shell
}

fn demand(shell: &ShellState) -> AnimationDemand {
    AnimationDemand::of(shell, /*shell_visible*/ true, /*focused*/ true)
}

#[test]
fn nothing_animates_when_hidden_idle_or_turned_off() {
    let idle = ShellState::snapshot_fixture();
    let mut animations_off = answering();
    animations_off.animations = false;

    assert_eq!(demand(&idle), AnimationDemand::default());
    assert_eq!(demand(&animations_off), AnimationDemand::default());
    assert_eq!(
        AnimationDemand::of(
            &answering(),
            /*shell_visible*/ false,
            /*focused*/ true
        ),
        AnimationDemand::default()
    );
}

#[test]
fn losing_focus_stops_ambient_animations_but_not_turn_activity() {
    let unfocused = |shell: &ShellState| {
        AnimationDemand::of(shell, /*shell_visible*/ true, /*focused*/ false)
    };
    let start_screen = start_screen();
    let answering = answering();

    assert_eq!(
        demand(&start_screen),
        AnimationDemand {
            logo: true,
            status: true,
            ..AnimationDemand::default()
        }
    );
    assert_eq!(unfocused(&start_screen), AnimationDemand::default());
    assert_eq!(
        demand(&answering),
        AnimationDemand {
            activity: true,
            status: true,
            ..AnimationDemand::default()
        }
    );
    assert_eq!(
        unfocused(&answering),
        AnimationDemand {
            activity: true,
            ..AnimationDemand::default()
        }
    );
}

#[test]
fn working_background_sessions_keep_their_rows_spinning() {
    let mut shell = ShellState::snapshot_fixture();
    let background = Box::new(answering());
    shell
        .background_sessions
        .insert(background.thread_id, background);

    assert_eq!(
        demand(&shell),
        AnimationDemand {
            status: true,
            ..AnimationDemand::default()
        }
    );
    shell.dashboard_visible = false;
    assert_eq!(demand(&shell), AnimationDemand::default());
}
