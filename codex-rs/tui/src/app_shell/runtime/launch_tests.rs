use super::*;
use crate::tui::test_support::make_test_tui;
use pretty_assertions::assert_eq;

#[tokio::test]
async fn a_cancel_key_or_closed_input_gives_up_on_a_busy_chat() -> Result<()> {
    let mut tui = make_test_tui()?;
    let key = |code| TuiEvent::Key(KeyEvent::new(code, KeyModifiers::NONE));
    for (input, left_for_the_shell) in [
        (
            vec![
                key(KeyCode::Char('x')),
                key(KeyCode::Esc),
                key(KeyCode::Char('y')),
            ],
            1,
        ),
        (vec![key(KeyCode::Char('x'))], 0),
    ] {
        let wait = CancellationToken::new();
        let (_handoff, mut writer_wait) = watch::channel(Some(wait.clone()));
        let mut tui_events = tokio_stream::iter(input);

        let result = show_loading_until_started(
            &mut tui,
            &mut tui_events,
            &mut writer_wait,
            /*animations*/ true,
            async {
                wait.cancelled().await;
                Err(writer_handoff::Canceled.into())
            },
        )
        .await;

        assert!(result.is_err_and(|error| error.is::<writer_handoff::Canceled>()));
        assert_eq!(
            tui_events.collect::<Vec<_>>().await.len(),
            left_for_the_shell
        );
    }
    Ok(())
}
