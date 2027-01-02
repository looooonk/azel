use super::super::test_support::Agent;
use super::super::test_support::PROJECT;
use super::super::test_support::events_until;
use super::super::test_support::fake_host;
use super::super::test_support::is_request;
use super::super::test_support::is_turn_completed;
use super::super::test_support::kinds;
use super::super::test_support::request_of;
use super::*;
use crate::HostEvent;
use crate::store::Store;
use crate::threads::AntigravityThread;
use codex_app_server_protocol::CommandExecutionStatus;
use codex_app_server_protocol::PatchApplyStatus;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ServerRequest;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::TurnStatus;
use codex_utils_absolute_path::AbsolutePathBuf;
use pretty_assertions::assert_eq;
use std::sync::Mutex;
use std::time::Duration;
use tokio::sync::Semaphore;
use tokio::sync::mpsc;
use tokio::task::JoinHandle;

fn text(text: &str) -> Vec<UserInput> {
    vec![UserInput::Text {
        text: text.to_string(),
        text_elements: Vec::new(),
    }]
}

async fn open() -> (
    AntigravityHost,
    mpsc::UnboundedReceiver<HostEvent>,
    Arc<Mutex<Agent>>,
    String,
) {
    let agent = Arc::new(Mutex::new(Agent::default()));
    let (host, events) = fake_host(Store::in_memory(), agent.clone());
    let cwd = AbsolutePathBuf::from_absolute_path(PROJECT).unwrap();
    let opened = host
        .start_thread(cwd, Vec::new(), AntigravitySettings::default())
        .await
        .unwrap();
    (host, events, agent, opened.thread.id)
}

async fn send(host: &AntigravityHost, id: &str, prompt: &str) -> Turn {
    host.start_turn(
        id,
        text(prompt),
        format!("client-{prompt}"),
        AntigravitySettings::default(),
    )
    .await
    .unwrap_or_else(|error| panic!("could not send {prompt:?}: {error:?}"))
}

fn completed_turn(events: &[HostEvent]) -> Turn {
    events
        .iter()
        .find_map(|event| match event {
            HostEvent::Notification(notification) => match &**notification {
                ServerNotification::TurnCompleted(completed) => Some(completed.turn.clone()),
                _ => None,
            },
            HostEvent::Request(_) => None,
        })
        .expect("no turn completed")
}

fn last_items(host: &AntigravityHost, id: &str) -> Vec<ThreadItemPayload> {
    let state = super::lock(&host.inner.state);
    let turns = state.sessions[id].translator.turns();
    turns
        .last()
        .unwrap()
        .items
        .iter()
        .map(|item| item.payload.clone())
        .collect()
}

#[tokio::test]
async fn streams_a_reply_as_a_turn() {
    let (host, mut events, _agent, id) = open().await;
    let turn = send(&host, &id, "say hi").await;
    assert_eq!(turn.status, TurnStatus::InProgress);
    let events = events_until(&mut events, is_turn_completed).await;
    assert_eq!(
        kinds(&events),
        [
            "turn/started",
            "thread/status/changed",
            "turn/modelActivity",
            "item/started",
            "item/completed",
            "item/started",
            "item/reasoning/textDelta",
            "item/completed",
            "item/started",
            "item/agentMessage/delta",
            "item/agentMessage/delta",
            "item/completed",
            "turn/modelActivity",
            "thread/tokenUsage/updated",
            "turn/completed",
        ]
    );
    assert_eq!(completed_turn(&events).status, TurnStatus::Completed);
    let items = last_items(&host, &id);
    assert!(matches!(
        &items[2],
        ThreadItemPayload::AgentMessage { text, .. } if text == "Done: say hi"
    ));
    assert!(!host.is_busy(&id));
}

#[tokio::test]
async fn applies_an_approved_edit() {
    let (host, mut events, _agent, id) = open().await;
    send(&host, &id, "edit the fixture").await;
    let seen = events_until(&mut events, is_request).await;
    let ServerRequest::FileChangeRequestApproval { request_id, params } =
        request_of(seen.last().unwrap())
    else {
        panic!("expected a file change approval");
    };
    assert_eq!(params.item_id, "call_edit");
    // The card shows the diff before the user answers.
    assert!(
        seen.iter()
            .any(|event| matches!(event, HostEvent::Notification(n)
        if matches!(&**n, ServerNotification::ItemStarted(started)
            if matches!(&started.item.payload, ThreadItemPayload::FileChange { changes, .. }
                if changes[0].diff.contains("+hello azel")))))
    );
    host.resolve(&request_id, serde_json::json!({"decision": "accept"}))
        .await
        .unwrap();
    let rest = events_until(&mut events, is_turn_completed).await;
    assert!(
        rest.iter()
            .any(|event| matches!(event, HostEvent::Notification(n)
        if matches!(**n, ServerNotification::ServerRequestResolved(_))))
    );
    let items = last_items(&host, &id);
    assert!(matches!(
        &items[1],
        ThreadItemPayload::FileChange {
            status: PatchApplyStatus::Completed,
            ..
        }
    ));
}

#[tokio::test]
async fn declines_a_command_the_user_denies() {
    let (host, mut events, agent, id) = open().await;
    send(&host, &id, "command to delete").await;
    let seen = events_until(&mut events, is_request).await;
    let ServerRequest::CommandExecutionRequestApproval { request_id, params } =
        request_of(seen.last().unwrap())
    else {
        panic!("expected a command approval");
    };
    assert_eq!(params.command.as_deref(), Some("rm fixture.txt"));
    host.resolve(&request_id, serde_json::json!({"decision": "decline"}))
        .await
        .unwrap();
    let rest = events_until(&mut events, is_turn_completed).await;
    assert_eq!(completed_turn(&rest).status, TurnStatus::Completed);
    let items = last_items(&host, &id);
    assert!(matches!(
        &items[1],
        ThreadItemPayload::CommandExecution {
            status: CommandExecutionStatus::Declined,
            ..
        }
    ));
    let answers: Vec<String> = agent.lock().unwrap().sessions[&id]
        .transcript
        .iter()
        .filter_map(|update| update["status"].as_str().map(str::to_string))
        .collect();
    assert_eq!(answers, ["failed"]);
}

#[tokio::test]
async fn stops_a_turn_and_takes_the_next_prompt() {
    let (host, mut events, agent, id) = open().await;
    send(&host, &id, "wait for me").await;
    events_until(&mut events, |event| {
        matches!(event, HostEvent::Notification(n)
            if matches!(**n, ServerNotification::AgentMessageDelta(_)))
    })
    .await;
    host.interrupt(&id).await.unwrap();
    let stopped = events_until(&mut events, is_turn_completed).await;
    assert_eq!(completed_turn(&stopped).status, TurnStatus::Interrupted);
    assert!(agent.lock().unwrap().methods().contains(&"session/cancel"));
    send(&host, &id, "again").await;
    let next = events_until(&mut events, is_turn_completed).await;
    assert_eq!(completed_turn(&next).status, TurnStatus::Completed);
}

#[tokio::test]
async fn cancels_a_pending_permission_request_when_stopped() {
    let (host, mut events, _agent, id) = open().await;
    send(&host, &id, "edit the fixture").await;
    let seen = events_until(&mut events, is_request).await;
    let ServerRequest::FileChangeRequestApproval { request_id, .. } =
        request_of(seen.last().unwrap())
    else {
        panic!("expected a file change approval");
    };
    host.interrupt(&id).await.unwrap();
    let rest = events_until(&mut events, is_turn_completed).await;
    assert!(
        rest.iter()
            .any(|event| matches!(event, HostEvent::Notification(n)
        if matches!(&**n, ServerNotification::ServerRequestResolved(resolved)
            if resolved.request_id == request_id)))
    );
    assert_eq!(completed_turn(&rest).status, TurnStatus::Interrupted);
    assert!(
        host.resolve(&request_id, serde_json::json!({"decision": "accept"}))
            .await
            .is_err()
    );
}

#[tokio::test]
async fn switches_full_access_for_one_conversation_in_a_shared_directory() {
    let (host, mut events, _, regular) = open().await;
    let cwd = AbsolutePathBuf::from_absolute_path(PROJECT).unwrap();
    let full = AntigravitySettings {
        mode: Some(AntigravitySettings::FULL_ACCESS.to_string()),
        ..AntigravitySettings::default()
    };
    let id = host
        .start_thread(cwd.clone(), Vec::new(), full.clone())
        .await
        .unwrap()
        .thread
        .id;
    send(&host, &id, "edit").await;
    let seen = events_until(&mut events, is_turn_completed).await;
    assert!(!seen.iter().any(is_request));

    host.update_settings(&id, full.clone()).await.unwrap();
    assert_ne!(
        host.default_settings().mode.as_deref(),
        Some(AntigravitySettings::FULL_ACCESS)
    );

    // The sibling still prompts, as does the original chat after switching back.
    for thread in [&regular, &id] {
        let ask = AntigravitySettings {
            mode: Some("default".to_string()),
            ..Default::default()
        };
        host.start_turn(thread, text("edit"), "ask".to_string(), ask)
            .await
            .unwrap();
        let seen = events_until(&mut events, is_request).await;
        let ServerRequest::FileChangeRequestApproval { request_id, .. } =
            request_of(seen.last().unwrap())
        else {
            panic!("expected an edit approval");
        };
        host.reject(&request_id).await.unwrap();
        events_until(&mut events, is_turn_completed).await;
    }
    // A normal turn can opt back in, and the choice survives releasing the chat.
    host.start_turn(&id, text("edit"), "full-again".to_string(), full)
        .await
        .unwrap();
    let seen = events_until(&mut events, is_turn_completed).await;
    assert!(!seen.iter().any(is_request));
    assert!(host.release(&id).await);
    let reopened = host.resume_thread(&id, cwd).await.unwrap();
    assert_eq!(reopened.turns.len(), 3);
    assert_eq!(
        host.thread_settings(&id).unwrap().mode.as_deref(),
        Some(AntigravitySettings::FULL_ACCESS)
    );
}

#[tokio::test]
async fn recovers_when_antigravity_exits() {
    let (host, mut events, agent, id) = open().await;
    host.update_settings(
        &id,
        AntigravitySettings {
            model: Some("gemini-4-hydrogen".to_string()),
            thought_level: Some("medium".to_string()),
            mode: None,
        },
    )
    .await
    .unwrap();
    send(&host, &id, "crash now").await;
    let failed = events_until(&mut events, is_turn_completed).await;
    let turn = completed_turn(&failed);
    assert_eq!(turn.status, TurnStatus::Failed);
    assert_eq!(
        turn.error.map(|error| error.message),
        Some("Antigravity stopped unexpectedly".to_string())
    );
    agent.lock().unwrap().received.clear();
    send(&host, &id, "hello again").await;
    let next = events_until(&mut events, is_turn_completed).await;
    assert_eq!(completed_turn(&next).status, TurnStatus::Completed);
    let agent = agent.lock().unwrap();
    assert_eq!(agent.processes, 2);
    // The new process reopens the conversation without a replay and gets
    // the user's settings back.
    assert_eq!(
        agent.methods()[..4],
        [
            "initialize",
            "session/resume",
            "session/set_config_option",
            "session/set_config_option"
        ]
    );
    assert_eq!(
        host.thread_settings(&id)
            .and_then(|settings| settings.model),
        Some("gemini-4-hydrogen".to_string())
    );
}

#[tokio::test]
async fn explains_a_quota_error() {
    let (host, mut events, _agent, id) = open().await;
    send(&host, &id, "quota please").await;
    let failed = events_until(&mut events, is_turn_completed).await;
    let message = completed_turn(&failed).error.unwrap().message;
    assert!(message.contains("agy usage"), "{message}");
}

#[tokio::test]
async fn sends_steering_after_the_reply_in_progress() {
    let (host, mut events, agent, id) = open().await;
    let turn = send(&host, &id, "slow one").await;
    let steered = host
        .steer(&id, text("and another"), "client-steer".to_string())
        .unwrap();
    assert_eq!(steered, turn.id);
    let done = events_until(&mut events, is_turn_completed).await;
    assert_eq!(completed_turn(&done).id, turn.id);
    let prompts: Vec<String> = agent
        .lock()
        .unwrap()
        .received
        .iter()
        .filter(|(method, _)| method == "session/prompt")
        .map(|(_, params)| params["prompt"][0]["text"].as_str().unwrap().to_string())
        .collect();
    assert_eq!(prompts, ["slow one", "and another"]);
    let users = last_items(&host, &id)
        .into_iter()
        .filter(|item| matches!(item, ThreadItemPayload::UserMessage { .. }))
        .count();
    assert_eq!(users, 2);
}

#[tokio::test]
async fn queues_a_message_behind_the_running_turn() {
    let (host, mut events, _agent, id) = open().await;
    send(&host, &id, "wait for me").await;
    let QueueOutcome::Queued(queued) = host
        .queue_add(&id, text("next"), "client-next".to_string())
        .await
        .unwrap()
    else {
        panic!("expected the message to be queued");
    };
    assert_eq!(host.queue_list(&id).unwrap(), [queued]);
    host.interrupt(&id).await.unwrap();
    events_until(&mut events, is_turn_completed).await;
    let next = events_until(&mut events, is_turn_completed).await;
    assert_eq!(completed_turn(&next).status, TurnStatus::Completed);
    assert_eq!(host.queue_list(&id).unwrap(), []);
    assert!(matches!(
        &last_items(&host, &id)[0],
        ThreadItemPayload::UserMessage { client_id: Some(client), .. } if client == "client-next"
    ));
}

#[tokio::test]
async fn refuses_a_second_turn_while_one_runs() {
    let (host, _events, _agent, id) = open().await;
    send(&host, &id, "wait for me").await;
    let error = host
        .start_turn(
            &id,
            text("too soon"),
            "c".to_string(),
            AntigravitySettings::default(),
        )
        .await
        .unwrap_err();
    assert_eq!(
        error.to_string(),
        "Antigravity is still working on this conversation"
    );
}

#[tokio::test]
async fn compacts_with_antigravitys_own_command() {
    let (host, mut events, _agent, id) = open().await;
    send(&host, &id, "say hi").await;
    events_until(&mut events, is_turn_completed).await;
    host.compact(&id).await.unwrap();
    let events = events_until(&mut events, is_turn_completed).await;
    assert_eq!(completed_turn(&events).status, TurnStatus::Completed);
    assert!(matches!(
        last_items(&host, &id).as_slice(),
        [.., ThreadItemPayload::AgentMessage { text, .. }] if text == "Done: /compact"
    ));
}

#[tokio::test]
async fn refuses_to_compact_without_the_command() {
    let agent = Arc::new(Mutex::new(Agent::default()));
    let (host, _events) = fake_host(Store::in_memory(), agent);
    assert!(matches!(
        host.compact("00000000-0000-4000-8000-000000000001").await,
        Err(BridgeError::Unsupported(_))
    ));
}

/// A conversation with one finished turn, `t0`, that a new host is opening.
struct Loading {
    host: AntigravityHost,
    events: mpsc::UnboundedReceiver<HostEvent>,
    agent: Arc<Mutex<Agent>>,
    id: String,
    /// Lets Antigravity replay the turn's message, then its reply.
    replay: Arc<Semaphore>,
    opening: JoinHandle<Result<AntigravityThread, BridgeError>>,
}

/// Opens a stored conversation up to where its replay is about to begin.
async fn load() -> Loading {
    let (stored, mut events, agent, id) = open().await;
    send(&stored, &id, "say hi").await;
    events_until(&mut events, is_turn_completed).await;
    let replay = Arc::new(Semaphore::new(0));
    {
        let mut agent = agent.lock().unwrap();
        agent.received.clear();
        agent.replay = Some(replay.clone());
    }
    let (host, events) = fake_host(Store::in_memory(), agent.clone());
    let opening = tokio::spawn({
        let (host, id) = (host.clone(), id.clone());
        let cwd = AbsolutePathBuf::from_absolute_path(PROJECT).unwrap();
        async move { host.resume_thread(&id, cwd).await }
    });
    until(|| agent.lock().unwrap().methods().contains(&"session/load")).await;
    Loading {
        host,
        events,
        agent,
        id,
        replay,
        opening,
    }
}

/// Lets other tasks run until `done`, failing the test if it never is.
async fn until(done: impl Fn() -> bool) {
    tokio::time::timeout(Duration::from_secs(5), async {
        while !done() {
            tokio::task::yield_now().await;
        }
    })
    .await
    .expect("timed out waiting for a condition");
}

#[tokio::test]
async fn a_turn_sent_as_the_history_loads_stays_out_of_it() {
    let Loading {
        host,
        agent,
        id,
        replay,
        opening,
        ..
    } = load().await;
    let early = tokio::spawn({
        let (host, id) = (host.clone(), id.clone());
        async move {
            host.start_turn(
                &id,
                text("early"),
                "client-early".to_string(),
                AntigravitySettings::default(),
            )
            .await
        }
    });
    // Nothing was replayed yet, so the session is busy only if it accepted
    // the turn, which would then wait for the load to end.
    until(|| early.is_finished() || host.is_busy(&id)).await;
    replay.close();

    let opened = opening.await.unwrap().unwrap();
    let turns: Vec<&str> = opened.turns.iter().map(|turn| turn.id.as_str()).collect();
    assert_eq!(turns, [format!("{id}:t0")]);
    assert!(matches!(early.await.unwrap(), Err(BridgeError::Busy)));
    assert!(!agent.lock().unwrap().methods().contains(&"session/prompt"));
}

#[tokio::test]
async fn cancelling_a_reader_does_not_leave_the_conversation_in_replay() {
    let Loading {
        host,
        agent,
        mut events,
        id,
        replay,
        opening,
    } = load().await;
    replay.add_permits(1);
    until(|| host.is_busy(&id)).await;
    opening.abort();
    assert!(opening.await.unwrap_err().is_cancelled());
    replay.close();

    let cwd = AbsolutePathBuf::from_absolute_path(PROJECT).unwrap();
    let opened = tokio::time::timeout(Duration::from_secs(5), host.read_thread(&id, cwd))
        .await
        .expect("a second reader must be able to open the conversation")
        .unwrap();
    assert_eq!(opened.turns.len(), 1);
    assert_eq!(opened.turns[0].status, TurnStatus::Completed);
    assert!(!host.is_busy(&id));
    assert_eq!(send(&host, &id, "next").await.id, format!("{id}:t1"));
    let next = events_until(&mut events, is_turn_completed).await;
    assert_eq!(completed_turn(&next).status, TurnStatus::Completed);
    let loads = agent
        .lock()
        .unwrap()
        .methods()
        .into_iter()
        .filter(|method| *method == "session/load")
        .count();
    assert_eq!(loads, 1);
}

#[tokio::test]
async fn refuses_messages_until_the_history_is_replayed() {
    let Loading {
        host,
        mut events,
        id,
        replay,
        opening,
        ..
    } = load().await;
    replay.add_permits(1);
    // The replayed turn is open until its reply follows.
    until(|| host.is_busy(&id)).await;
    let client = || "client-early".to_string();
    let errors = [
        host.start_turn(&id, text("early"), client(), AntigravitySettings::default())
            .await
            .err(),
        host.steer(&id, text("early"), client()).err(),
        host.queue_add(&id, text("early"), client()).await.err(),
        host.queue_start(&id).await.err(),
    ]
    .map(|error| error.map(|error| error.to_string()));
    let busy = || Some(BridgeError::Busy.to_string());
    assert_eq!(errors, [busy(), busy(), busy(), busy()]);
    assert_eq!(host.queue_list(&id).unwrap(), []);

    replay.close();
    opening.await.unwrap().unwrap();
    assert!(!host.is_busy(&id));
    assert_eq!(send(&host, &id, "next").await.id, format!("{id}:t1"));
    let next = events_until(&mut events, is_turn_completed).await;
    assert_eq!(completed_turn(&next).status, TurnStatus::Completed);
}
