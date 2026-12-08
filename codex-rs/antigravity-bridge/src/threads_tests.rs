use super::*;
use pretty_assertions::assert_eq;

fn info(cwd: &str, title: Option<&str>) -> SessionInfo {
    serde_json::from_value(serde_json::json!({
        "sessionId": "00000000-0000-4000-8000-000000000001",
        "cwd": cwd,
        "title": title,
        "updatedAt": "2026-12-01T10:00:00Z",
    }))
    .unwrap()
}

#[test]
fn lists_a_conversation_as_an_antigravity_thread() {
    let thread = listed_thread(
        &info("/workspace/project", Some("Fix the parser")),
        "1.5.26",
    )
    .unwrap();
    assert_eq!(
        (
            thread.id.as_str(),
            thread.model_provider.as_str(),
            thread.name.as_deref(),
            thread.preview.as_str(),
            thread.updated_at,
            thread.cli_version.as_str(),
        ),
        (
            "00000000-0000-4000-8000-000000000001",
            ANTIGRAVITY_PROVIDER_ID,
            Some("Fix the parser"),
            "Fix the parser",
            1_796_119_200,
            "1.5.26",
        )
    );
    assert!(matches_search(&thread, "parser"));
    assert!(!matches_search(&thread, "lexer"));
}

#[test]
fn skips_conversations_without_an_absolute_directory() {
    assert_eq!(listed_thread(&info("relative/dir", None), "1.5.26"), None);
}

#[test]
fn matches_conversations_to_their_directory() {
    let cwd = AbsolutePathBuf::from_absolute_path("/workspace/project").unwrap();
    assert!(in_directory(&info("/workspace/project", None), &cwd));
    assert!(!in_directory(&info("/workspace/other", None), &cwd));
}
