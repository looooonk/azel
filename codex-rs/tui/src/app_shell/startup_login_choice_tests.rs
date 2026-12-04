use super::*;

#[tokio::test]
async fn claude_start_is_remembered_across_launches() -> io::Result<()> {
    let codex_home = tempfile::tempdir()?;
    assert!(!starts_with_claude(codex_home.path()).await);

    remember_claude(codex_home.path()).await?;

    assert!(starts_with_claude(codex_home.path()).await);
    Ok(())
}

#[tokio::test]
async fn damaged_record_shows_the_sign_in_screen_again() -> io::Result<()> {
    let codex_home = tempfile::tempdir()?;
    let path = choice_path(codex_home.path());
    tokio::fs::create_dir_all(path.parent().expect("record has a directory")).await?;

    for contents in [
        "",
        "{",
        "[]",
        "{\"start_claude_without_codex_login\":\"yes\"}",
    ] {
        tokio::fs::write(&path, contents).await?;
        assert!(!starts_with_claude(codex_home.path()).await, "{contents:?}");
    }

    tokio::fs::write(&path, "{}").await?;
    assert!(!starts_with_claude(codex_home.path()).await);
    remember_claude(codex_home.path()).await?;
    assert!(starts_with_claude(codex_home.path()).await);
    Ok(())
}
