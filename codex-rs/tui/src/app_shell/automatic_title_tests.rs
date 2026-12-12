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
    assert!(shell.automatic_title.notifications.is_none());
    server.shutdown().await?;
    Ok(())
}
