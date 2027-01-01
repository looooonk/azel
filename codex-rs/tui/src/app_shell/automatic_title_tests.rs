use super::*;
use pretty_assertions::assert_eq;

#[test]
fn only_short_single_line_structured_titles_are_used() {
    assert_eq!(
        parse_title(r#"{"title":"  Fix café menus "}"#),
        Some("Fix café menus".to_string())
    );
    for bad in [
        "not json",
        "{}",
        r#"{"title":" "}"#,
        r#"{"title":"a\nb"}"#,
        r#"{"title":"A far too long suggestion for this thread"}"#,
    ] {
        assert_eq!(parse_title(bad), None);
    }
}

#[tokio::test]
async fn disabled_first_prompt_is_never_retried_on_followup() -> Result<()> {
    let home = tempfile::tempdir()?;
    let config = crate::legacy_core::config::ConfigBuilder::default()
        .codex_home(home.path().to_path_buf())
        .fallback_cwd(Some(home.path().to_path_buf()))
        .loader_overrides(codex_config::LoaderOverrides::without_managed_config_for_tests())
        .build()
        .await?;
    let mut server = crate::start_embedded_app_server_for_picker(&config).await?;
    let mut shell = ShellState::snapshot_fixture();
    shell.replace_started_session(server.start_thread(&config).await?);
    assert!(shell.automatic_title.eligible);
    shell.settings.titles_disabled = true;
    shell.start_automatic_title(&server, "first");
    shell.settings.titles_disabled = false;
    shell.start_automatic_title(&server, "later");
    assert!(!shell.automatic_title.eligible);
    assert!(
        shell
            .automatic_title
            .attempts
            .iter()
            .all(|slot| slot.get().is_none())
    );
    server.shutdown().await?;
    Ok(())
}

#[test]
fn late_completions_stay_with_their_original_title_request() {
    let title = AutomaticTitle::new(true);
    let (first, mut original) = mpsc::unbounded_channel();
    let (second, mut retry) = mpsc::unbounded_channel();
    for (slot, id, sender) in [(0, "original", first), (1, "retry", second)] {
        assert!(
            title.attempts[slot]
                .set(TitleTurn {
                    id: id.to_string(),
                    sender
                })
                .is_ok()
        );
    }
    let completion: ServerNotification = serde_json::from_value(json!({
        "method": "turn/completed",
        "params": { "threadId": "original", "turn": {"id": "first", "status": "completed", "items": []} }
    })).expect("title completion");
    assert!(title.forward(&completion));
    assert!(
        matches!(original.try_recv(), Ok(ServerNotification::TurnCompleted(turn)) if turn.turn.id == "first")
    );
    assert!(retry.try_recv().is_err());
}
