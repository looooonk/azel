use super::*;
use pretty_assertions::assert_eq;
use std::path::PathBuf;

const OLDER: &str = "0f0e0d0c-0b0a-4908-8706-050403020100";
const NEWER: &str = "1f1e1d1c-1b1a-4918-8716-151413121110";
// Claude Code accepts a caller-chosen session ID, which can be a UUIDv7.
const NEWEST_V7: &str = "019dabc1-0ef5-7431-b81c-03037f51f62c";

fn thread(id: &str, cwd: &std::path::Path, updated_at: i64) -> Thread {
    serde_json::from_value(serde_json::json!({
        "id": id,
        "sessionId": id,
        "forkedFromId": null,
        "parentThreadId": null,
        "preview": "",
        "ephemeral": false,
        "projectId": null,
        "modelProvider": "claude-code",
        "model": null,
        "reasoningEffort": null,
        "createdAt": 1,
        "updatedAt": updated_at,
        "recencyAt": updated_at,
        "status": {"type": "notLoaded"},
        "path": cwd.join(format!("{id}.jsonl")),
        "cwd": cwd,
        "cliVersion": "",
        "originator": null,
        "source": "cli",
        "threadSource": null,
        "agentNickname": null,
        "agentRole": null,
        "gitInfo": null,
        "name": null,
        "turns": [],
    }))
    .expect("a thread")
}

fn ids(threads: &[Thread]) -> Vec<&str> {
    threads.iter().map(|thread| thread.id.as_str()).collect()
}

#[test]
fn last_reopens_the_most_recently_updated_session_in_the_directory() {
    let here = tempfile::tempdir().expect("a directory");
    let elsewhere = tempfile::tempdir().expect("a directory");
    let threads = vec![
        thread(OLDER, here.path(), 10),
        thread(NEWER, here.path(), 30),
        thread(NEWEST_V7, elsewhere.path(), 50),
    ];

    let in_directory = recorded_in(threads.clone(), Some(here.path()));
    assert_eq!(ids(&in_directory), vec![OLDER, NEWER]);
    assert_eq!(
        most_recent(in_directory).map(|target| (target.path, target.thread_id.to_string())),
        Some((None::<PathBuf>, NEWER.to_string()))
    );

    // `--all` drops the directory filter, and a UUIDv7 session still counts.
    assert_eq!(
        most_recent(recorded_in(threads, None))
            .map(|target| (target.path, target.thread_id.to_string())),
        Some((None, NEWEST_V7.to_string()))
    );
}

#[test]
fn no_session_in_the_directory_means_no_target() {
    let here = tempfile::tempdir().expect("a directory");
    let elsewhere = tempfile::tempdir().expect("a directory");
    let threads = vec![thread(OLDER, elsewhere.path(), 10)];

    assert!(most_recent(recorded_in(threads, Some(here.path()))).is_none());
    assert!(most_recent(Vec::new()).is_none());
}

#[test]
fn a_title_names_exactly_one_session() -> Result<()> {
    let here = tempfile::tempdir().expect("a directory");
    let mut build = thread(OLDER, here.path(), 10);
    build.name = Some("Fix the build".to_string());
    let mut untitled = thread(NEWER, here.path(), 20);
    untitled.preview = "first prompt".to_string();
    let threads = vec![build, untitled];

    let by_title = titled(threads.clone(), "Fix the build")?;
    assert_eq!(
        by_title.map(|target| target.thread_id.to_string()),
        Some(OLDER.to_string())
    );
    // An untitled session goes by its first prompt, as it is listed.
    let by_prompt = titled(threads.clone(), "first prompt")?;
    assert_eq!(
        by_prompt.map(|target| target.thread_id.to_string()),
        Some(NEWER.to_string())
    );
    assert!(titled(threads.clone(), "Fix")?.is_none());
    assert!(titled(threads, " ")?.is_none());
    Ok(())
}

#[test]
fn a_title_shared_by_two_sessions_asks_for_the_id() {
    let here = tempfile::tempdir().expect("a directory");
    let mut first = thread(OLDER, here.path(), 10);
    first.name = Some("Fix the build".to_string());
    let mut second = thread(NEWER, here.path(), 20);
    second.name = Some("Fix the build".to_string());

    let error = titled(vec![first, second], "Fix the build").expect_err("ambiguous title");

    assert_eq!(
        error.to_string(),
        format!(
            "multiple Claude Code sessions match 'Fix the build' ({OLDER} and {NEWER}); use the session UUID"
        )
    );
}

#[cfg(unix)]
#[test]
fn a_directory_reached_through_a_symlink_still_matches() {
    let root = tempfile::tempdir().expect("a directory");
    let real = root.path().join("real");
    let link = root.path().join("link");
    std::fs::create_dir(&real).expect("a directory");
    std::os::unix::fs::symlink(&real, &link).expect("a symlink");

    let matching = recorded_in(vec![thread(OLDER, &real, 10)], Some(&link));

    assert_eq!(ids(&matching), vec![OLDER]);
}
