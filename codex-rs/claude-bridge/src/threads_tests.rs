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
    store.set_defaults(defaults.clone()).expect("defaults");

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
fn an_unreadable_store_starts_empty() {
    let dir = tempfile::tempdir().expect("temp dir");
    let path = dir.path().join("claude-sessions.json");
    std::fs::write(&path, "not json").expect("write");
    assert_eq!(
        LocalStore::load(path).defaults(),
        &crate::ThreadSettings::default()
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
