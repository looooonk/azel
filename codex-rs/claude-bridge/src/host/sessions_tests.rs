use super::*;
use pretty_assertions::assert_eq;

#[tokio::test]
async fn a_fork_before_a_turn_ends_at_the_reply_before_its_prompt() {
    let dir = tempfile::tempdir().expect("temp dir");
    let transcript = dir.path().join("session.jsonl");
    let records = [
        r#"{"type":"user","uuid":"prompt-1","message":{"content":"Remember APPLE"}}"#,
        r#"{"type":"assistant","uuid":"reply-1","message":{"content":[{"type":"text","text":"OK"}]}}"#,
        r#"{"type":"assistant","uuid":"side-1","isSidechain":true,"message":{"content":[]}}"#,
        r#"{"type":"user","uuid":"prompt-2","message":{"content":"Remember BANANA"}}"#,
        r#"{"type":"assistant","uuid":"reply-2","message":{"content":[{"type":"text","text":"OK"}]}}"#,
    ];
    std::fs::write(&transcript, records.join("\n")).expect("write transcript");

    assert_eq!(
        last_reply_before(&transcript, "prompt-2")
            .await
            .expect("found"),
        Some("reply-1".to_string())
    );
    assert_eq!(
        last_reply_before(&transcript, "prompt-1")
            .await
            .expect("found"),
        None
    );
    assert!(last_reply_before(&transcript, "missing").await.is_err());
}
