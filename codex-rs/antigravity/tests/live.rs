//! Live checks against the installed `agy` and the user's own Antigravity
//! sign-in. Ignored by default; run them with
//! `just test -p azel-antigravity --run-ignored only`. The prompt test uses
//! Gemini 4 Hydrogen at the Medium thinking level and a one-word reply.

#![allow(clippy::expect_used, clippy::unwrap_used)]

use azel_antigravity::AcpClient;
use azel_antigravity::AntigravityBinary;
use azel_antigravity::Handler;
use azel_antigravity::Incoming;
use azel_antigravity::protocol::ContentBlock;
use azel_antigravity::protocol::MODEL_OPTION;
use azel_antigravity::protocol::SessionUpdate;
use azel_antigravity::protocol::StopReason;
use azel_antigravity::protocol::THOUGHT_LEVEL_OPTION;
use azel_antigravity::protocol::config_option;
use pretty_assertions::assert_eq;
use std::sync::Arc;
use std::sync::Mutex;

const MODEL: &str = "gemini-4-hydrogen";
const LEVEL: &str = "medium";

async fn client(dir: &std::path::Path) -> (AcpClient, Arc<Mutex<String>>, AntigravityBinary) {
    let binary = AntigravityBinary::locate().await.expect("agy is installed");
    let reply = Arc::new(Mutex::new(String::new()));
    let sink = reply.clone();
    let handler: Handler = Arc::new(move |incoming| {
        if let Incoming::Update(notification) = incoming
            && let SessionUpdate::AgentMessageChunk { content, .. } = notification.update
            && let Some(text) = content.text()
        {
            sink.lock().unwrap().push_str(text);
        }
    });
    let client = AcpClient::spawn(
        &binary,
        dir,
        azel_antigravity::ToolPermissions::Configured,
        handler,
    )
    .await
    .expect("agy acp starts and completes the handshake");
    (client, reply, binary)
}

/// Deletes a conversation the test stored, through agy itself.
fn forget(binary: &AntigravityBinary, id: &str) {
    let status = std::process::Command::new(binary.path())
        .args(["conversations", "clean", "--yes", id])
        .stdout(std::process::Stdio::null())
        .status()
        .unwrap();
    assert!(status.success());
}

#[tokio::test]
#[ignore = "runs the installed agy with the user's sign-in"]
async fn selects_hydrogen_at_medium_and_the_server_confirms_it() {
    let dir = tempfile::tempdir().unwrap();
    let (client, _, _) = client(dir.path()).await;
    let setup = client.new_session(dir.path(), &[]).await.unwrap();
    let id = setup.session_id;
    client
        .set_config_option(&id, MODEL_OPTION, MODEL)
        .await
        .unwrap();
    let options = client
        .set_config_option(&id, THOUGHT_LEVEL_OPTION, LEVEL)
        .await
        .unwrap();
    let accepted = (
        config_option(&options, MODEL_OPTION).and_then(|o| o.current()),
        config_option(&options, THOUGHT_LEVEL_OPTION).and_then(|o| o.current()),
    );
    assert_eq!(accepted, (Some(MODEL), Some(LEVEL)));
    client.close_session(&id).await.unwrap();
    client.shutdown().await;
}

#[tokio::test]
#[ignore = "runs the installed agy with the user's sign-in and quota"]
async fn runs_a_prompt_turn() {
    let dir = tempfile::tempdir().unwrap();
    let (client, reply, binary) = client(dir.path()).await;
    let id = client
        .new_session(dir.path(), &[])
        .await
        .unwrap()
        .session_id;
    client
        .set_config_option(&id, MODEL_OPTION, MODEL)
        .await
        .unwrap();
    client
        .set_config_option(&id, THOUGHT_LEVEL_OPTION, LEVEL)
        .await
        .unwrap();
    let prompt = vec![ContentBlock::Text {
        text: "Without using tools, reply with exactly: ok".to_string(),
    }];
    let response = client.prompt(&id, prompt).await.unwrap();
    assert_eq!(response.stop(), StopReason::EndTurn);
    assert_eq!(reply.lock().unwrap().trim().to_lowercase(), "ok");
    client.shutdown().await;
    forget(&binary, &id);
}

#[tokio::test]
#[ignore = "runs the installed agy with the user's sign-in"]
async fn reads_the_account_quota() {
    let binary = AntigravityBinary::locate().await.expect("agy is installed");
    let report = binary.quota().await.unwrap();
    assert!(!report.groups.is_empty(), "agy usage lists no quota groups");
    for group in &report.groups {
        assert!(!group.name.is_empty());
        assert!(
            group.buckets.iter().any(|bucket| bucket
                .remaining_fraction
                .is_some_and(|left| (0.0..=1.0).contains(&left))),
            "{} has no limit with a fraction left",
            group.name
        );
    }
}
