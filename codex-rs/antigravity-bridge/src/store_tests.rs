use super::*;
use pretty_assertions::assert_eq;

fn settings(model: &str, level: &str) -> AntigravitySettings {
    AntigravitySettings {
        model: Some(model.to_string()),
        thought_level: Some(level.to_string()),
        mode: None,
    }
}

#[test]
fn windows_share_one_file_without_overwriting_each_other() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("antigravity-sessions.json");
    let mut first = Store::load(path.clone());
    let mut second = Store::load(path.clone());
    first
        .update_session("a", |record| {
            record.settings = settings("gemini-4-hydrogen", "medium")
        })
        .unwrap();
    second.set_archived("b", /*archived*/ true).unwrap();
    second
        .merge_defaults(&settings("gemini-4-hydrogen", "medium"))
        .unwrap();
    let mut reader = Store::load(path);
    reader.refresh();
    assert_eq!(
        reader.session("a").map(|record| record.settings.clone()),
        Some(settings("gemini-4-hydrogen", "medium"))
    );
    assert!(reader.is_archived("b"));
    assert_eq!(reader.defaults(), &settings("gemini-4-hydrogen", "medium"));
}

#[test]
fn keeps_records_a_newer_window_wrote() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("antigravity-sessions.json");
    std::fs::write(&path, r#"{"defaults":{"model":"m"},"futureRecord":[1,2]}"#).unwrap();
    let mut store = Store::load(path.clone());
    store.set_archived("x", /*archived*/ true).unwrap();
    let written: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(written["futureRecord"], serde_json::json!([1, 2]));
    assert_eq!(written["defaults"], serde_json::json!({"model": "m"}));
}

#[test]
fn sets_a_damaged_file_aside_instead_of_overwriting_it() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("antigravity-sessions.json");
    std::fs::write(&path, "{ not json").unwrap();
    let mut store = Store::load(path.clone());
    store.set_archived("x", /*archived*/ true).unwrap();
    let kept = std::fs::read_dir(dir.path())
        .unwrap()
        .filter_map(Result::ok)
        .filter(|entry| entry.file_name().to_string_lossy().contains("damaged"))
        .count();
    assert_eq!(kept, 1);
    assert!(Store::load(path).is_archived("x"));
}
