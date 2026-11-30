use super::*;
use pretty_assertions::assert_eq;
use serde_json::json;

const THREAD: &str = "7f48aad0-b99f-409d-acf8-023c80ad56c4";

fn cwd() -> AbsolutePathBuf {
    AbsolutePathBuf::try_from(std::path::PathBuf::from("/work")).expect("absolute path")
}

fn message(value: Value) -> OutputMessage {
    OutputMessage::parse_line(&value.to_string()).expect("a valid message")
}

fn turn(id: &str, text: &str) -> PendingTurn {
    PendingTurn {
        id: id.to_string(),
        input: vec![codex_app_server_protocol::UserInput::Text {
            text: text.to_string(),
            text_elements: Vec::new(),
        }],
        client_id: format!("client-{id}"),
    }
}

fn result() -> OutputMessage {
    message(json!({
        "type": "result", "subtype": "success", "is_error": false, "session_id": THREAD,
        "result": "done", "duration_ms": 1200,
        "usage": {"input_tokens": 10, "output_tokens": 20, "cache_read_input_tokens": 100, "cache_creation_input_tokens": 5},
        "modelUsage": {"claude-haiku-5-5": {"contextWindow": 200000}},
    }))
}

/// A short name for each notification, to compare event sequences.
fn kinds(events: &[ServerNotification]) -> Vec<String> {
    events
        .iter()
        .map(|event| match event {
            ServerNotification::TurnStarted(started) => format!("turn started {}", started.turn.id),
            ServerNotification::TurnCompleted(completed) => {
                format!("turn completed {:?}", completed.turn.status)
            }
            ServerNotification::ItemStarted(started) => {
                format!("item started {}", started.item.id())
            }
            ServerNotification::ItemCompleted(completed) => {
                format!("item completed {}", completed.item.id())
            }
            ServerNotification::AgentMessageDelta(delta) => format!("delta {}", delta.delta),
            ServerNotification::ThreadStatusChanged(changed) => {
                format!("status {:?}", changed.status)
            }
            ServerNotification::TurnModelActivity(activity) => {
                format!("activity {:?}", activity.activity)
            }
            ServerNotification::ThreadTokenUsageUpdated(_) => "usage".to_string(),
            ServerNotification::ThreadQueueChanged(_) => "queue changed".to_string(),
            other => format!("{other:?}").chars().take(40).collect(),
        })
        .collect()
}

#[test]
fn a_streamed_reply_becomes_a_live_agent_message() {
    let mut translator = Translator::new(THREAD.to_string(), cwd());
    let mut events = translator
        .begin_turn(&turn("t1", "hi"))
        .expect("idle session starts the turn");
    for line in [
        json!({"type": "stream_event", "session_id": THREAD, "event": {"type": "message_start", "message": {"id": "msg_1", "model": "claude-haiku-5-5"}}}),
        json!({"type": "stream_event", "session_id": THREAD, "event": {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}}),
        json!({"type": "stream_event", "session_id": THREAD, "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Hel"}}}),
        json!({"type": "stream_event", "session_id": THREAD, "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "lo"}}}),
        json!({"type": "stream_event", "session_id": THREAD, "event": {"type": "content_block_stop", "index": 0}}),
        json!({"type": "assistant", "session_id": THREAD, "uuid": "a1", "message": {"id": "msg_1", "model": "claude-haiku-5-5", "content": [{"type": "text", "text": "Hello"}], "usage": {"input_tokens": 10, "output_tokens": 2}}}),
    ] {
        events.extend(translator.translate(&message(line)).events);
    }
    let finished = translator.translate(&result());
    events.extend(finished.events);

    assert_eq!(
        kinds(&events),
        vec![
            "turn started t1",
            "status Active { active_flags: [] }",
            "item started t1:user",
            "item completed t1:user",
            "activity Generating",
            "item started msg_1:0",
            "delta Hel",
            "delta lo",
            "item completed msg_1:0",
            "usage",
            "turn completed Completed",
            "status Idle",
        ]
    );
    let usage = events.iter().find_map(|event| match event {
        ServerNotification::ThreadTokenUsageUpdated(updated) => Some(updated.token_usage.clone()),
        _ => None,
    });
    assert_eq!(
        usage.map(|usage| (usage.total.total_tokens, usage.model_context_window)),
        Some((135, Some(200_000)))
    );
    assert_eq!(finished.send, None);
}

#[test]
fn a_queued_turn_starts_when_the_running_one_ends() {
    let mut translator = Translator::new(THREAD.to_string(), cwd());
    translator.begin_turn(&turn("t1", "first")).expect("starts");
    assert!(translator.begin_turn(&turn("t2", "second")).is_none());
    assert_eq!(
        kinds(&translator.enqueue(turn("t2", "second"))),
        vec!["queue changed"]
    );

    let finished = translator.translate(&result());
    assert_eq!(finished.send, Some(turn("t2", "second")));
    assert_eq!(
        kinds(&finished.events)[2..],
        [
            "turn started t2",
            "status Active { active_flags: [] }",
            "item started t2:user",
            "item completed t2:user",
            "queue changed",
        ]
    );
    assert!(translator.queued().next().is_none());
}

#[test]
fn subagent_messages_belong_to_the_subagents_thread() {
    let mut translator = Translator::new(THREAD.to_string(), cwd());
    translator
        .begin_turn(&turn("t1", "delegate"))
        .expect("starts");
    let spawned = translator
        .translate(&message(json!({
            "type": "assistant", "session_id": THREAD, "uuid": "a1",
            "message": {"id": "msg_1", "model": "claude-haiku-5-5", "content": [
                {"type": "tool_use", "id": "toolu_agent", "name": "Agent",
                 "input": {"description": "Look", "prompt": "Run ls", "subagent_type": "general-purpose"}}],
             "usage": {"input_tokens": 1, "output_tokens": 1}},
        })))
        .events;
    let child = spawned
        .iter()
        .find_map(|event| match event {
            ServerNotification::TurnStarted(started) if started.thread_id != THREAD => {
                Some(started.thread_id.clone())
            }
            _ => None,
        })
        .expect("the subagent gets a thread");
    let path = spawned.iter().find_map(|event| match event {
        ServerNotification::ItemStarted(started) => match &started.item.payload {
            ThreadItemPayload::SubAgentActivity {
                agent_path, model, ..
            } => Some((agent_path.clone(), model.clone())),
            _ => None,
        },
        _ => None,
    });
    assert_eq!(
        path,
        Some((
            "/root/general_purpose_1".to_string(),
            Some("claude-haiku-5-5".to_string())
        ))
    );

    let inner = translator.translate(&message(json!({
        "type": "assistant", "session_id": THREAD, "uuid": "s1", "parent_tool_use_id": "toolu_agent",
        "message": {"id": "msg_sub", "model": "claude-haiku-5-5", "content": [{"type": "text", "text": "two files"}],
                    "usage": {"input_tokens": 1, "output_tokens": 1}},
    })));
    assert!(
        inner
            .events
            .iter()
            .all(|event| matches!(event, ServerNotification::ItemStarted(started) if started.thread_id == child)
                || matches!(event, ServerNotification::ItemCompleted(completed) if completed.thread_id == child))
    );

    let returned = translator.translate(&message(json!({
        "type": "user", "session_id": THREAD,
        "tool_use_result": {"status": "completed", "agentId": "a1b2"},
        "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_agent", "content": "two files"}]},
    })));
    let child_finished = returned.events.iter().any(|event| {
        matches!(event, ServerNotification::TurnCompleted(done) if done.thread_id == child && done.turn.status == TurnStatus::Completed)
    });
    assert!(child_finished, "the subagent's turn ends with its call");

    let record = translator
        .subagent_record(&child)
        .expect("the subagent is recorded");
    assert_eq!(
        (
            record.name.as_str(),
            record.turns.len(),
            record.turns[0].items_view
        ),
        ("general_purpose_1", 1, TurnItemsView::Full)
    );
}

#[test]
fn background_work_keeps_its_item_running_until_the_task_ends() {
    let output = tempfile::NamedTempFile::new().expect("temp file");
    std::fs::write(output.path(), "ci-finished\n").expect("write output");
    let mut translator = Translator::new(THREAD.to_string(), cwd());
    translator.begin_turn(&turn("t1", "watch")).expect("starts");
    translator.translate(&message(json!({
        "type": "assistant", "session_id": THREAD, "uuid": "a1",
        "message": {"id": "msg_1", "model": "m", "content": [
            {"type": "tool_use", "id": "toolu_bg", "name": "Bash", "input": {"command": "sleep 20", "run_in_background": true}}],
         "usage": {"input_tokens": 1, "output_tokens": 1}},
    })));
    translator.translate(&message(json!({
        "type": "system", "subtype": "task_started", "session_id": THREAD, "task_id": "b1",
        "tool_use_id": "toolu_bg", "description": "Wait for CI", "is_backgrounded": true, "task_type": "local_bash",
    })));
    let launched = translator.translate(&message(json!({
        "type": "user", "session_id": THREAD,
        "tool_use_result": {"stdout": "", "stderr": "", "backgroundTaskId": "b1"},
        "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_bg", "content": "Command running in background with ID: b1."}]},
    })));
    assert!(launched.events.is_empty(), "the command keeps running");
    let running = translator.background_tasks();
    assert_eq!(
        running
            .iter()
            .map(|task| (
                task.task_id.as_str(),
                task.kind,
                task.status,
                task.backgrounded
            ))
            .collect::<Vec<_>>(),
        vec![("b1", TaskKind::Shell, TaskStatus::Running, true)]
    );

    translator.translate(&result());
    let done = translator.translate(&message(json!({
        "type": "system", "subtype": "task_notification", "session_id": THREAD, "task_id": "b1",
        "tool_use_id": "toolu_bg", "status": "completed", "output_file": output.path(),
    })));
    let completed = done.events.iter().find_map(|event| match event {
        ServerNotification::ItemCompleted(completed) => {
            Some((completed.turn_id.clone(), completed.item.payload.clone()))
        }
        _ => None,
    });
    let Some((
        turn_id,
        ThreadItemPayload::CommandExecution {
            status,
            aggregated_output,
            ..
        },
    )) = completed
    else {
        panic!("the command completes when its task does");
    };
    assert_eq!(
        (turn_id.as_str(), status, aggregated_output.as_deref()),
        (
            "t1",
            codex_app_server_protocol::CommandExecutionStatus::Completed,
            Some("ci-finished\n")
        )
    );
    assert_eq!(
        translator.background_tasks()[0].status,
        TaskStatus::Completed
    );
}
