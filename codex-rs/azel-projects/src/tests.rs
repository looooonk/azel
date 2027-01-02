use super::*;

#[test]
fn local_stores_resolve_aliases_but_remote_paths_keep_the_servers_spelling() -> Result<()> {
    let home = tempfile::tempdir()?;
    let nested = home.path().join("nested");
    std::fs::create_dir(&nested)?;
    let alias = nested.join("..");
    let canonical = home.path().canonicalize()?;
    assert_eq!(
        SessionSource::Codex(&alias).key(),
        serde_json::json!(["codex", "local", canonical]).to_string()
    );
    let remote_home = alias.to_str().context("expected a UTF-8 path")?;
    let remote = SessionSource::RemoteCodex {
        host: "remote:dev",
        home: remote_home,
    };
    assert_eq!(
        remote.key(),
        serde_json::json!(["codex", "remote:dev", remote_home]).to_string()
    );
    let missing = nested.join("not_created_yet");
    assert_eq!(
        SessionSource::Antigravity(&missing).key(),
        serde_json::json!(["antigravity", "local", missing]).to_string()
    );
    Ok(())
}

#[tokio::test]
async fn imported_assignments_and_deletions_survive_restarts_and_retries() -> Result<()> {
    let home = tempfile::tempdir()?;
    let legacy = vec![
        LegacyProject {
            native_id: "old".into(),
            name: "Work".into(),
            roots: vec![PathBuf::from("/work")],
            members: vec![
                ("codex".into(), "shared".into()),
                ("claude".into(), "shared".into()),
            ],
            ..Default::default()
        },
        LegacyProject {
            native_id: "empty".into(),
            name: "Empty".into(),
            ..Default::default()
        },
    ];
    let db = Catalog::open(home.path()).await?;
    assert_eq!(
        db.import("codex", "local", &legacy).await?,
        ImportCounts {
            projects: 2,
            sessions: 2
        }
    );
    let projects = db.projects().await?;
    assert_eq!(projects[0].roots["local"], [PathBuf::from("/work")]);
    db.assign("claude", "shared", None).await?;
    db.assign("codex", "shared", Some(&projects[1].id)).await?;
    db.delete(&projects[0].id).await?;
    let next = Catalog::open(home.path()).await?;
    assert_eq!(
        next.import("codex", "local", &legacy).await?,
        ImportCounts::default()
    );
    assert_eq!(next.projects().await?.len(), 1);
    assert_eq!(next.membership("claude", "shared").await?, None);
    assert_eq!(
        next.membership("codex", "shared").await?,
        Some(projects[1].id.clone())
    );
    next.delete(&projects[1].id).await?;
    assert_eq!(next.membership("codex", "shared").await?, None);
    Ok(())
}

#[tokio::test]
async fn two_clients_share_order_and_keep_same_ids_from_distinct_sources() -> Result<()> {
    let home = tempfile::tempdir()?;
    let (a, b) = tokio::try_join!(Catalog::open(home.path()), Catalog::open(home.path()))?;
    let one = a.create("One", None).await?;
    let two = b.create("Two", None).await?;
    tokio::try_join!(
        a.assign("host-a", "identical", Some(&one)),
        b.assign("host-b", "identical", Some(&two))
    )?;
    b.shift(&two, OrderChange::Earlier).await?;
    a.rename(&one, "Renamed").await?;
    assert_eq!(
        a.projects()
            .await?
            .into_iter()
            .map(|p| p.name)
            .collect::<Vec<_>>(),
        ["Two", "Renamed"]
    );
    assert_eq!(a.membership("host-a", "identical").await?, Some(one));
    assert_eq!(a.membership("host-b", "identical").await?, Some(two));
    Ok(())
}

#[tokio::test]
async fn unsupported_database_versions_preserve_the_catalog() -> Result<()> {
    let home = tempfile::tempdir()?;
    let db = Catalog::open(home.path()).await?;
    let id = db.create("Keep", None).await?;
    sqlx::query("PRAGMA user_version=20")
        .execute(&db.pool)
        .await?;
    assert!(Catalog::open(home.path()).await.is_err());
    assert_eq!(db.projects().await?[0].id, id);
    Ok(())
}

#[tokio::test]
async fn switching_harnesses_moves_only_the_replaced_draft() -> Result<()> {
    let home = tempfile::tempdir()?;
    let db = Catalog::open(home.path()).await?;
    let project = db.create("Drafts", Some(("codex", "old"))).await?;
    db.transfer(("codex", "old"), ("claude", "new"), &project)
        .await?;
    assert_eq!(db.membership("codex", "old").await?, None);
    assert_eq!(db.membership("claude", "new").await?, Some(project.clone()));

    let moved = db.create("Other", Some(("claude", "new"))).await?;
    db.transfer(("claude", "new"), ("codex", "replacement"), &project)
        .await?;
    assert_eq!(db.membership("claude", "new").await?, Some(moved));
    assert_eq!(db.membership("codex", "replacement").await?, Some(project));
    Ok(())
}

#[tokio::test]
async fn changing_a_directory_preserves_other_windows_edits_and_detects_a_stale_row() {
    let home = tempfile::tempdir().unwrap();
    let catalog = Catalog::open(home.path()).await.unwrap();
    let project = catalog.create("Shared", None).await.unwrap();
    let first = Path::new("/first");
    let second = Path::new("/second");
    let renamed = Path::new("/renamed");
    catalog
        .edit_root(&project, "local", None, Some(first))
        .await
        .unwrap();
    catalog
        .edit_root(&project, "local", None, Some(second))
        .await
        .unwrap();
    catalog
        .edit_root(&project, "remote:work", None, Some(first))
        .await
        .unwrap();
    assert_eq!(
        catalog
            .edit_root(&project, "local", Some((0, first)), Some(renamed))
            .await
            .unwrap(),
        vec![renamed.to_owned(), second.to_owned()]
    );
    assert!(
        catalog
            .edit_root(&project, "local", Some((0, first)), None)
            .await
            .is_err()
    );
    let roots = catalog.projects().await.unwrap().remove(0).roots;
    assert_eq!(roots["local"], vec![renamed.to_owned(), second.to_owned()]);
    assert_eq!(roots["remote:work"], vec![first.to_owned()]);
}

#[tokio::test]
async fn desktop_order_rejects_stale_or_invalid_moves_and_preserves_tui_shifts() -> Result<()> {
    let home = tempfile::tempdir()?;
    let db = Catalog::open(home.path()).await?;
    let a = db.create("A", None).await?;
    let b = db.create("B", None).await?;
    let c = db.create("C", None).await?;
    let original = [a.0.clone(), b.0.clone(), c.0.clone()];
    let moved = [c.0.clone(), a.0.clone(), b.0.clone()];
    assert!(db.reorder(&original, &moved[..2]).await.is_err());
    let duplicate = [a.0.clone(), a.0.clone(), c.0.clone()];
    assert!(db.reorder(&original, &duplicate).await.is_err());
    db.reorder(&original, &moved).await?;
    let tui = Catalog::open(home.path()).await?;
    tui.shift(&a, OrderChange::Later).await?;
    assert!(db.reorder(&moved, &original).await.is_err());
    let ids: Vec<_> = db.projects().await?.into_iter().map(|p| p.id).collect();
    assert_eq!(ids, [c, b, a]);
    Ok(())
}
