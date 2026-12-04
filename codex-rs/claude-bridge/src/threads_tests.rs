use super::*;
use pretty_assertions::assert_eq;

fn cwd() -> AbsolutePathBuf {
    AbsolutePathBuf::try_from(PathBuf::from("/work")).expect("absolute path")
}

#[test]
fn the_store_keeps_archive_state_projects_and_defaults() {
    let dir = tempfile::tempdir().expect("temp dir");
    let path = dir.path().join("azel").join("claude-sessions.json");
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(&path, r#"{"projects":{"s1":"p1"}}"#).unwrap();
    let mut store = LocalStore::load(path.clone());
    store.set_archived("s1", true).unwrap();
    let defaults = crate::ThreadSettings {
        model: Some("haiku".to_string()),
        effort: Some("low".to_string()),
        permission_mode: None,
        fast_mode: Some(false),
    };
    store.merge_defaults(defaults.clone()).expect("defaults");

    let reloaded = LocalStore::load(path);
    assert_eq!(
        (
            reloaded.is_archived("s1"),
            reloaded.projects.get("s1").map(String::as_str),
            reloaded.defaults().clone()
        ),
        (true, Some("p1"), defaults)
    );
    let mut reloaded = reloaded;
    reloaded.forget("s1").expect("forget");
    assert_eq!(
        (
            reloaded.is_archived("s1"),
            reloaded.projects.get("s1").map(String::as_str)
        ),
        (false, None)
    );
}

#[test]
fn a_damaged_store_starts_empty_and_is_set_aside_on_the_next_edit() {
    let dir = tempfile::tempdir().expect("temp dir");
    let path = dir.path().join("claude-sessions.json");
    std::fs::write(&path, "not json").expect("write");
    let mut store = LocalStore::load(path.clone());
    assert_eq!(store.defaults(), &crate::ThreadSettings::default());

    store.set_archived("s1", true).expect("archive");

    let damaged: Vec<String> = std::fs::read_dir(dir.path())
        .expect("list")
        .filter_map(Result::ok)
        .filter(|entry| {
            entry
                .file_name()
                .to_string_lossy()
                .starts_with("claude-sessions.json.damaged-")
        })
        .map(|entry| std::fs::read_to_string(entry.path()).expect("read damaged"))
        .collect();
    assert_eq!(
        (damaged, LocalStore::load(path).is_archived("s1")),
        (vec!["not json".to_string()], true)
    );
}

#[test]
fn an_unchanged_edit_recovers_the_last_read_store_without_losing_newer_fields() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("claude-sessions.json");
    std::fs::write(&path, r#"{"archived":["s1"],"future":{"value":2}}"#).unwrap();
    let mut store = LocalStore::load(path.clone());
    std::fs::write(&path, "damaged").unwrap();
    store.set_archived("s1", true).unwrap();
    let saved: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(saved["archived"], serde_json::json!(["s1"]));
    assert_eq!(saved["future"]["value"], 2);
}

#[test]
fn windows_see_and_keep_each_others_edits() {
    let dir = tempfile::tempdir().expect("temp dir");
    let path = dir.path().join("claude-sessions.json");
    let mut first = LocalStore::load(path.clone());
    let mut second = LocalStore::load(path);

    first.set_archived("s1", true).expect("archive");
    first
        .merge_defaults(crate::ThreadSettings {
            model: Some("opus".to_string()),
            permission_mode: Some(PermissionMode::BypassPermissions),
            ..Default::default()
        })
        .expect("first window's choice");
    // The second window still holds what it loaded at startup.
    second
        .merge_defaults(crate::ThreadSettings {
            effort: Some("low".to_string()),
            ..Default::default()
        })
        .expect("second window's choice");
    first.refresh();

    let merged = crate::ThreadSettings {
        model: Some("opus".to_string()),
        effort: Some("low".to_string()),
        permission_mode: Some(PermissionMode::BypassPermissions),
        fast_mode: None,
    };
    assert_eq!(
        (
            first.defaults().clone(),
            second.defaults().clone(),
            second.is_archived("s1")
        ),
        (merged.clone(), merged, true)
    );
}

#[test]
fn a_session_remembers_its_own_choices_until_forgotten() {
    let dir = tempfile::tempdir().expect("temp dir");
    let path = dir.path().join("claude-sessions.json");
    let mut store = LocalStore::load(path.clone());
    store
        .update_session("s1", |choices| {
            choices.permission_mode = Some(PermissionMode::BypassPermissions);
            choices.additional_dirs = vec![PathBuf::from("/work/docs")];
        })
        .expect("remember");

    let reloaded = LocalStore::load(path.clone());
    assert_eq!(
        (reloaded.session("s1"), reloaded.session("s2")),
        (
            SessionChoices {
                permission_mode: Some(PermissionMode::BypassPermissions),
                additional_dirs: vec![PathBuf::from("/work/docs")],
            },
            SessionChoices::default()
        )
    );

    store.forget("s1").expect("forget");
    assert_eq!(
        LocalStore::load(path).session("s1"),
        SessionChoices::default()
    );
}

#[test]
fn a_store_written_by_an_older_azel_still_loads() {
    let dir = tempfile::tempdir().expect("temp dir");
    let path = dir.path().join("claude-sessions.json");
    std::fs::write(
        &path,
        r#"{"archived":["s1"],"projects":{"s1":"p1"},"defaults":{"model":"haiku","permission_mode":"acceptEdits"}}"#,
    )
    .expect("write");

    let store = LocalStore::load(path);
    assert_eq!(
        (
            store.is_archived("s1"),
            store.defaults().clone(),
            store.session("s1")
        ),
        (
            true,
            crate::ThreadSettings {
                model: Some("haiku".to_string()),
                effort: None,
                permission_mode: Some(PermissionMode::AcceptEdits),
                fast_mode: None,
            },
            SessionChoices::default()
        )
    );
}

#[test]
fn a_new_thread_is_marked_as_claude_code() {
    let thread = new_thread("s1", cwd(), 10);
    assert_eq!(
        (
            thread.model_provider.as_str(),
            thread.created_at,
            thread.status
        ),
        (CLAUDE_PROVIDER_ID, 10, ThreadStatus::NotLoaded)
    );
}

#[test]
fn search_matches_titles_and_prompts_ignoring_case() {
    let mut thread = new_thread("s1", cwd(), 10);
    thread.name = Some("Fix the Parser".to_string());
    thread.preview = "why does calc fail".to_string();
    assert_eq!(
        [
            matches_search(&thread, "parser"),
            matches_search(&thread, "CALC"),
            matches_search(&thread, "deploy"),
        ],
        [true, true, false]
    );
}

#[test]
fn deleting_a_transcript_removes_its_subagent_transcripts() {
    let dir = tempfile::tempdir().expect("temp dir");
    let transcript = dir.path().join("s1.jsonl");
    std::fs::write(&transcript, "{}\n").expect("write");
    std::fs::create_dir_all(dir.path().join("s1").join("subagents")).expect("mkdir");
    delete_transcript(&transcript).expect("delete");
    assert_eq!(
        (transcript.exists(), dir.path().join("s1").exists()),
        (false, false)
    );
    // Deleting again is not an error.
    delete_transcript(&transcript).expect("delete again");
}

#[cfg(unix)]
#[test]
fn deleting_a_side_chat_folder_removes_a_folder_and_follows_no_link() {
    let dir = tempfile::tempdir().expect("temp dir");
    let path = |name: &str| dir.path().join(name);
    std::fs::create_dir_all(path("kept/subagents")).expect("mkdir");
    std::fs::write(path("kept/subagents/agent-a.meta.json"), "{}").expect("write");
    std::fs::write(path("file"), "{}").expect("write");
    std::os::unix::fs::symlink(path("kept"), path("link")).expect("link");
    // The side chat's own folder, with a link in it to what someone else keeps.
    std::fs::create_dir_all(path("side/subagents")).expect("mkdir");
    std::fs::write(path("side/subagents/agent-b.meta.json"), "{}").expect("write");
    std::os::unix::fs::symlink(path("kept"), path("side/subagents/link")).expect("link");

    for name in ["side", "link", "file", "missing"] {
        delete_side_chat_folder(&path(name)).expect("delete");
    }

    let mut left: Vec<(String, bool)> = std::fs::read_dir(dir.path())
        .expect("list")
        .map(|entry| {
            let entry = entry.expect("entry");
            let is_link = entry.file_type().expect("entry type").is_symlink();
            (entry.file_name().to_string_lossy().into_owned(), is_link)
        })
        .collect();
    left.sort();
    assert_eq!(
        (left, path("kept/subagents/agent-a.meta.json").is_file()),
        (
            vec![
                ("file".to_string(), false),
                ("kept".to_string(), false),
                ("link".to_string(), true),
            ],
            true
        )
    );
}
