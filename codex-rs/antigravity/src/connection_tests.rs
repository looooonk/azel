use super::*;
use crate::protocol::SessionUpdate;
use crate::test_support::fake_agent;
use pretty_assertions::assert_eq;

/// A handler that records what it receives.
fn recorder() -> (Handler, Arc<Mutex<Vec<Incoming>>>) {
    let seen = Arc::new(Mutex::new(Vec::new()));
    let sink = seen.clone();
    (Arc::new(move |incoming| lock(&sink).push(incoming)), seen)
}

#[tokio::test]
async fn matches_answers_to_requests_in_any_order() {
    let ((reader, writer), mut agent) = fake_agent();
    let (handler, _) = recorder();
    let connection = Arc::new(Connection::start(reader, writer, handler));
    let first = tokio::spawn({
        let connection = connection.clone();
        async move { connection.request::<_, Value>("first", &json!({})).await }
    });
    let first_id = agent.next().await["id"].clone();
    let second = tokio::spawn({
        let connection = connection.clone();
        async move { connection.request::<_, Value>("second", &json!({})).await }
    });
    let second_id = agent.next().await["id"].clone();
    agent
        .send(json!({"jsonrpc": "2.0", "id": second_id, "result": "two"}))
        .await;
    agent
        .send(json!({"jsonrpc": "2.0", "id": first_id, "result": "one"}))
        .await;
    assert_eq!(first.await.unwrap().unwrap(), json!("one"));
    assert_eq!(second.await.unwrap().unwrap(), json!("two"));
}

#[tokio::test]
async fn handles_updates_sent_before_an_answer_before_the_caller_resumes() {
    let ((reader, writer), mut agent) = fake_agent();
    let (handler, seen) = recorder();
    let connection = Arc::new(Connection::start(reader, writer, handler));
    let load = tokio::spawn({
        let connection = connection.clone();
        async move {
            connection
                .request::<_, Value>("session/load", &json!({}))
                .await
        }
    });
    let id = agent.next().await["id"].clone();
    for text in ["first", "second"] {
        agent
            .send(json!({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": "s",
                "update": {"sessionUpdate": "user_message_chunk", "content": {"type": "text", "text": text}},
            }}))
            .await;
    }
    agent
        .send(json!({"jsonrpc": "2.0", "id": id, "result": {}}))
        .await;
    load.await.unwrap().unwrap();
    let texts: Vec<String> = lock(&seen)
        .iter()
        .filter_map(|incoming| match incoming {
            Incoming::Update(SessionNotification {
                update: SessionUpdate::UserMessageChunk { content },
                ..
            }) => content.text().map(str::to_string),
            _ => None,
        })
        .collect();
    assert_eq!(texts, ["first", "second"]);
}

#[tokio::test]
async fn passes_permission_requests_on_and_sends_the_answer_back() {
    let ((reader, writer), mut agent) = fake_agent();
    let (handler, seen) = recorder();
    let connection = Connection::start(reader, writer, handler);
    agent
        .send(
            json!({"jsonrpc": "2.0", "id": "7", "method": "session/request_permission", "params": {
                "sessionId": "s",
                "toolCall": {"toolCallId": "t", "kind": "execute", "title": "ls"},
                "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"}],
            }}),
        )
        .await;
    // The handler runs on the reading task; wait for it.
    for _ in 0..100 {
        if !lock(&seen).is_empty() {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    let id = match lock(&seen).first() {
        Some(Incoming::Permission { id, request }) => {
            assert_eq!(request.tool_call.tool_call_id, "t");
            id.clone()
        }
        other => panic!("expected a permission request, got {other:?}"),
    };
    connection
        .respond(
            &id,
            json!({"outcome": {"outcome": "selected", "optionId": "allow"}}),
        )
        .unwrap();
    assert_eq!(
        agent.next().await,
        json!({"jsonrpc": "2.0", "id": "7", "result": {"outcome": {"outcome": "selected", "optionId": "allow"}}})
    );
}

#[tokio::test]
async fn answers_requests_azel_does_not_implement_with_an_error() {
    let ((reader, writer), mut agent) = fake_agent();
    let (handler, seen) = recorder();
    let _connection = Connection::start(reader, writer, handler);
    agent
        .send(json!({"jsonrpc": "2.0", "id": 3, "method": "fs/read_text_file", "params": {"path": "/x"}}))
        .await;
    assert_eq!(
        agent.next().await,
        json!({"jsonrpc": "2.0", "id": 3, "error": {"code": -32601, "message": "Azel does not implement fs/read_text_file"}})
    );
    assert_eq!(*lock(&seen), Vec::<Incoming>::new());
}

#[tokio::test]
async fn reports_errors_and_skips_unreadable_lines() {
    let ((reader, writer), mut agent) = fake_agent();
    let (handler, _) = recorder();
    let connection = Arc::new(Connection::start(reader, writer, handler));
    let request = tokio::spawn({
        let connection = connection.clone();
        async move {
            connection
                .request::<_, Value>("session/new", &json!({}))
                .await
        }
    });
    let id = agent.next().await["id"].clone();
    agent.send_line("this is not JSON").await;
    agent
        .send(json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32000, "message": "Authentication required"}}))
        .await;
    let error = request.await.unwrap().unwrap_err();
    assert_eq!(
        error.rpc(),
        Some(&RpcError {
            code: -32000,
            message: "Authentication required".to_string(),
            data: None,
        })
    );
}

#[tokio::test]
async fn fails_waiting_requests_when_the_agent_goes_away() {
    let ((reader, writer), mut agent) = fake_agent();
    let (handler, seen) = recorder();
    let connection = Arc::new(Connection::start(reader, writer, handler));
    let request = tokio::spawn({
        let connection = connection.clone();
        async move {
            connection
                .request::<_, Value>("session/prompt", &json!({}))
                .await
        }
    });
    agent.next().await;
    drop(agent);
    assert!(request.await.unwrap().unwrap_err().is_closed());
    assert!(connection.is_closed());
    assert_eq!(*lock(&seen), vec![Incoming::Closed]);
    let later = connection
        .request::<_, Value>("session/list", &json!({}))
        .await;
    assert!(later.unwrap_err().is_closed());
}
