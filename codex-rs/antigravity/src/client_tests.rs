use super::*;
use crate::protocol::ContentBlock;
use crate::test_support::fake_agent;
use pretty_assertions::assert_eq;

fn ignore() -> Handler {
    Arc::new(|_| {})
}

#[tokio::test]
async fn introduces_itself_as_azel_and_offers_no_client_methods() {
    let ((reader, writer), mut agent) = fake_agent();
    let client = tokio::spawn(AcpClient::connect(reader, writer, ignore()));
    let request = agent.complete_handshake().await;
    let client = client.await.unwrap().unwrap();
    assert_eq!(
        request["params"],
        json!({
            "protocolVersion": 1,
            "clientCapabilities": {"fs": {"readTextFile": false, "writeTextFile": false}, "terminal": false},
            "clientInfo": {"name": "azel", "title": "Azel", "version": env!("CARGO_PKG_VERSION")},
        })
    );
    assert_eq!(
        client
            .info()
            .agent_info
            .as_ref()
            .map(|info| info.name.as_str()),
        Some("Antigravity ACP Server")
    );
    assert!(client.info().agent_capabilities.load_session);
}

#[tokio::test]
async fn refuses_an_agent_on_another_protocol_version() {
    let ((reader, writer), mut agent) = fake_agent();
    let client = tokio::spawn(AcpClient::connect(reader, writer, ignore()));
    let request = agent.next().await;
    agent
        .send(json!({"jsonrpc": "2.0", "id": request["id"], "result": {"protocolVersion": 2}}))
        .await;
    let error = client.await.unwrap().err().unwrap();
    assert!(matches!(error, AntigravityError::Protocol(_)), "{error}");
}

#[tokio::test]
async fn sends_session_requests_in_acp_shape() {
    let ((reader, writer), mut agent) = fake_agent();
    let client = tokio::spawn(AcpClient::connect(reader, writer, ignore()));
    agent.complete_handshake().await;
    let client = Arc::new(client.await.unwrap().unwrap());

    let new = tokio::spawn({
        let client = client.clone();
        async move {
            client
                .new_session(
                    Path::new("/workspace/project"),
                    &[PathBuf::from("/workspace/lib")],
                )
                .await
        }
    });
    let request = agent.next().await;
    assert_eq!(
        request["params"],
        json!({"cwd": "/workspace/project", "additionalDirectories": ["/workspace/lib"], "mcpServers": []})
    );
    let mut reply: Value =
        serde_json::from_str(include_str!("../tests/fixtures/1.5.26/session_new.jsonl").trim())
            .unwrap();
    reply["id"] = request["id"].clone();
    agent.send(reply).await;
    let setup = new.await.unwrap().unwrap();
    assert_eq!(setup.session_id, "00000000-0000-4000-8000-000000000001");
    assert_eq!(setup.current_mode.as_deref(), Some("default"));
    assert_eq!(setup.plan.as_deref(), Some("Example Plan"));

    let set = tokio::spawn({
        let client = client.clone();
        async move {
            client
                .set_config_option("s", "model", "gemini-4-hydrogen")
                .await
        }
    });
    let request = agent.next().await;
    assert_eq!(request["method"], "session/set_config_option");
    assert_eq!(
        request["params"],
        json!({"sessionId": "s", "configId": "model", "value": "gemini-4-hydrogen"})
    );
    agent
        .send(
            json!({"jsonrpc": "2.0", "id": request["id"], "result": {"configOptions": [
                {"id": "model", "currentValue": "gemini-4-hydrogen", "options": []}
            ]}}),
        )
        .await;
    let options = set.await.unwrap().unwrap();
    assert_eq!(options[0].current(), Some("gemini-4-hydrogen"));

    let prompt = tokio::spawn({
        let client = client.clone();
        async move {
            client
                .prompt(
                    "s",
                    vec![ContentBlock::Text {
                        text: "hi".to_string(),
                    }],
                )
                .await
        }
    });
    let request = agent.next().await;
    assert_eq!(
        request["params"],
        json!({"sessionId": "s", "prompt": [{"type": "text", "text": "hi"}]})
    );
    client.cancel("s").unwrap();
    assert_eq!(
        agent.next().await,
        json!({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": "s"}})
    );
    agent
        .send(json!({"jsonrpc": "2.0", "id": request["id"], "result": {"stopReason": "cancelled"}}))
        .await;
    assert_eq!(
        prompt.await.unwrap().unwrap().stop(),
        crate::protocol::StopReason::Cancelled
    );
}

#[tokio::test]
async fn follows_session_list_pages() {
    let ((reader, writer), mut agent) = fake_agent();
    let client = tokio::spawn(AcpClient::connect(reader, writer, ignore()));
    agent.complete_handshake().await;
    let client = Arc::new(client.await.unwrap().unwrap());
    let list = tokio::spawn({
        let client = client.clone();
        async move { client.list_sessions().await }
    });
    let first = agent.next().await;
    assert_eq!(first["params"], json!({}));
    agent
        .send(json!({"jsonrpc": "2.0", "id": first["id"], "result": {
            "sessions": [{"sessionId": "a", "cwd": "/w", "title": "A", "updatedAt": "2026-12-08T19:54:10Z"}],
            "nextCursor": "page-2",
        }}))
        .await;
    let second = agent.next().await;
    assert_eq!(second["params"], json!({"cursor": "page-2"}));
    agent
        .send(json!({"jsonrpc": "2.0", "id": second["id"], "result": {
            "sessions": [{"sessionId": "b", "cwd": "/w"}],
        }}))
        .await;
    let ids: Vec<String> = list
        .await
        .unwrap()
        .unwrap()
        .into_iter()
        .map(|session| session.session_id)
        .collect();
    assert_eq!(ids, ["a", "b"]);
}

#[cfg(unix)]
#[tokio::test]
async fn reports_what_agy_printed_when_it_exits_during_the_handshake() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("agy");
    crate::test_support::write_executable(
        &path,
        "#!/bin/sh\n\
         if [ \"$1\" = --version ]; then echo 1.5.26; exit 0; fi\n\
         if [ \"$2\" = --help ]; then echo 'Agent Client Protocol'; exit 0; fi\n\
         read line\n\
         echo 'agy: could not open settings' >&2\n\
         exit 3\n",
    );
    let binary = AntigravityBinary::at_path(&path).await.unwrap();
    let error = AcpClient::spawn(&binary, dir.path(), ToolPermissions::Configured, ignore())
        .await
        .err()
        .unwrap();
    assert_eq!(
        error.to_string(),
        "Antigravity stopped unexpectedly: agy: could not open settings"
    );
}
