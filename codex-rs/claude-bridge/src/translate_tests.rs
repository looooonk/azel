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
        settings: crate::ThreadSettings::default(),
    }
}

/// Starts a user turn the way the host does once its input has been sent.
fn begin(translator: &mut Translator, pending: &PendingTurn) -> Option<Vec<ServerNotification>> {
    translator
        .reserve_turn(pending)
        .then(|| translator.announce_turn())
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
    let mut events =
        begin(&mut translator, &turn("t1", "hi")).expect("idle session starts the turn");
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
fn a_queued_turn_starts_once_it_is_sent_after_the_running_one_ends() {
    let mut translator = Translator::new(THREAD.to_string(), cwd());
    begin(&mut translator, &turn("t1", "first")).expect("starts");
    assert!(!translator.reserve_turn(&turn("t2", "second")));
    assert_eq!(
        kinds(&translator.enqueue(turn("t2", "second"))),
        vec!["queue changed"]
    );

    // The session is reserved for the queued turn, which is not reported
    // until the reader has sent it.
    let finished = translator.translate(&result());
    assert_eq!(finished.send, Some(turn("t2", "second")));
    assert_eq!(
        (
            kinds(&finished.events)[1..].to_vec(),
            translator.is_busy(),
            translator.running_turn_id().map(str::to_string),
        ),
        (vec!["turn completed Completed".to_string()], true, None)
    );
    assert_eq!(
        kinds(&translator.announce_turn()),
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
fn a_turn_that_could_not_be_sent_leaves_no_trace() {
    let mut translator = Translator::new(THREAD.to_string(), cwd());
    assert!(translator.reserve_turn(&turn("t1", "lost")));
    assert!(translator.is_busy());
    assert!(translator.abandon_turn("t1"));
    assert_eq!(
        (translator.is_busy(), kinds(&translator.announce_turn())),
        (false, Vec::<String>::new())
    );

    // A queued turn that cannot be sent goes back to the front of the queue.
    translator.enqueue(turn("t2", "second"));
    translator.enqueue(turn("t3", "third"));
    assert_eq!(translator.reserve_next_queued(), Some(turn("t2", "second")));
    assert!(translator.abandon_turn("t2"));
    assert_eq!(
        translator.queued().cloned().collect::<Vec<_>>(),
        vec![turn("t2", "second"), turn("t3", "third")]
    );

    // A turn that was reported is no longer given up.
    translator.delete_queued("t2");
    translator.delete_queued("t3");
    begin(&mut translator, &turn("t4", "sent")).expect("starts");
    assert!(!translator.abandon_turn("t4"));
    assert_eq!(translator.running_turn_id(), Some("t4"));
}

#[test]
fn a_reply_that_arrives_before_its_turn_is_reported_reports_it_first() {
    let mut translator = Translator::new(THREAD.to_string(), cwd());
    assert!(translator.reserve_turn(&turn("t1", "hi")));
    let events = translator
        .translate(&message(json!({"type": "assistant", "session_id": THREAD, "uuid": "a1", "message": {"id": "msg_1", "model": "claude-haiku-5-5", "content": [{"type": "text", "text": "Hello"}], "usage": {"input_tokens": 10, "output_tokens": 2}}})))
        .events;
    assert_eq!(
        kinds(&events)[..4],
        [
            "turn started t1",
            "status Active { active_flags: [] }",
            "item started t1:user",
            "item completed t1:user",
        ]
    );
    // The host's own report then has nothing left to add.
    assert_eq!(kinds(&translator.announce_turn()), Vec::<String>::new());

    // Even a bare result, such as a local command's, ends a reported turn.
    let mut translator = Translator::new(THREAD.to_string(), cwd());
    assert!(translator.reserve_turn(&turn("t2", "/cost")));
    let finished = kinds(&translator.translate(&result()).events);
    assert_eq!(
        (
            finished.first().cloned(),
            finished[finished.len() - 2..].to_vec(),
            translator.is_busy()
        ),
        (
            Some("turn started t2".to_string()),
            vec![
                "turn completed Completed".to_string(),
                "status Idle".to_string()
            ],
            false
        )
    );
}

#[test]
fn queued_turns_stay_queued_when_claude_code_exits() {
    let mut translator = Translator::new(THREAD.to_string(), cwd());
    begin(&mut translator, &turn("t1", "first")).expect("starts");
    translator.enqueue(turn("t2", "second"));

    let exited = kinds(&translator.process_exited("Claude Code exited.".to_string()));
    assert_eq!(
        (
            exited[exited.len() - 3..].to_vec(),
            translator.is_busy(),
            translator.queued().cloned().collect::<Vec<_>>(),
        ),
        (
            vec![
                "turn completed Failed".to_string(),
                "status Idle".to_string(),
                "queue changed".to_string(),
            ],
            false,
            vec![turn("t2", "second")]
        )
    );

    // The user can start the queued turn again once Claude Code is back.
    assert_eq!(translator.reserve_next_queued(), Some(turn("t2", "second")));
    // An exit does not fail a turn that was never sent: its sender gives it up.
    assert_eq!(
        kinds(&translator.process_exited("again".to_string())),
        Vec::<String>::new()
    );
    assert!(translator.is_busy());
}

#[test]
fn an_interrupt_claude_code_refused_does_not_end_the_turn_as_interrupted() {
    let mut translator = Translator::new(THREAD.to_string(), cwd());
    begin(&mut translator, &turn("t1", "work")).expect("starts");
    assert_eq!(translator.mark_interrupted(), Some("t1".to_string()));
    translator.clear_interrupted("t1");
    let finished = translator.translate(&result());
    assert!(kinds(&finished.events).contains(&"turn completed Completed".to_string()));

    begin(&mut translator, &turn("t2", "work")).expect("starts");
    translator.mark_interrupted();
    let finished = translator.translate(&result());
    assert!(kinds(&finished.events).contains(&"turn completed Interrupted".to_string()));
}

#[test]
fn the_context_window_is_the_sessions_own_models() {
    let window = |model: Option<&str>, usage: Value| {
        let mut translator = Translator::new(THREAD.to_string(), cwd());
        begin(&mut translator, &turn("t1", "hi")).expect("starts");
        if let Some(model) = model {
            translator.translate(&message(json!({"type": "assistant", "session_id": THREAD, "uuid": "a1", "message": {"id": "msg_1", "model": model, "content": [{"type": "text", "text": "Hello"}], "usage": {"input_tokens": 1, "output_tokens": 1}}})));
        }
        let finished = translator.translate(&message(json!({
            "type": "result", "subtype": "success", "is_error": false, "session_id": THREAD,
            "result": "done", "duration_ms": 1, "usage": {}, "modelUsage": usage,
        })));
        finished.events.iter().find_map(|event| match event {
            ServerNotification::ThreadTokenUsageUpdated(updated) => {
                updated.token_usage.model_context_window
            }
            _ => None,
        })
    };
    let helper_is_larger = json!({
        "claude-haiku-5-5": {"contextWindow": 200_000},
        "claude-opus-5-5[1m]": {"contextWindow": 1_000_000},
    });
    assert_eq!(
        (
            window(Some("claude-haiku-5-5"), helper_is_larger.clone()),
            // Usage can be keyed by a longer name than the reply carries.
            window(Some("claude-opus-5-5"), helper_is_larger.clone()),
            // With no reply to name the model, the largest is the best guess.
            window(None, helper_is_larger),
            window(
                None,
                json!({"claude-haiku-5-5": {"contextWindow": 200_000}})
            ),
            window(Some("claude-haiku-5-5"), Value::Null),
        ),
        (
            Some(200_000),
            Some(1_000_000),
            Some(1_000_000),
            Some(200_000),
            None
        )
    );
}

#[test]
fn only_the_latest_finished_background_tasks_are_kept() {
    let mut translator = Translator::new(THREAD.to_string(), cwd());
    let system = |subtype: &str, fields: Value| {
        let mut record = json!({"type": "system", "subtype": subtype, "session_id": THREAD});
        record
            .as_object_mut()
            .expect("an object")
            .extend(fields.as_object().expect("fields").clone());
        message(record)
    };
    assert_eq!(translator.background_tasks_revision(), 0);
    translator.translate(&system(
        "task_started",
        json!({"task_id": "keeps-running", "task_type": "local_bash", "description": "server"}),
    ));
    let started = translator.background_tasks_revision();
    assert!(started > 0);
    for index in 0..40 {
        let task_id = format!("task-{index}");
        translator.translate(&system(
            "task_started",
            json!({"task_id": task_id, "task_type": "local_bash", "description": "build"}),
        ));
        translator.translate(&system(
            "task_notification",
            json!({"task_id": task_id, "status": "completed"}),
        ));
    }

    let tasks = translator.background_tasks();
    let finished: Vec<&str> = tasks
        .iter()
        .filter(|task| task.status != TaskStatus::Running)
        .map(|task| task.task_id.as_str())
        .collect();
    assert_eq!(
        (
            tasks.first().map(|task| task.task_id.as_str()),
            finished.len(),
            finished.contains(&"task-39"),
            finished.contains(&"task-7"),
        ),
        (Some("keeps-running"), 32, true, false)
    );

    // Nothing changes the revision while nothing changes the tasks.
    let settled = translator.background_tasks_revision();
    assert!(settled > started);
    translator.translate(&system(
        "task_notification",
        json!({"task_id": "task-39", "status": "completed"}),
    ));
    assert_eq!(translator.background_tasks_revision(), settled);
}

#[test]
fn subagent_messages_belong_to_the_subagents_thread() {
    let mut translator = Translator::new(THREAD.to_string(), cwd());
    begin(&mut translator, &turn("t1", "delegate")).expect("starts");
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
fn finishing_nested_work_releases_settled_agent_trees() {
    let mut translator = Translator::new(THREAD.to_string(), cwd());
    begin(&mut translator, &turn("t1", "delegate")).expect("starts");
    let call = |id: String| crate::items::ToolCall {
        id,
        name: "Agent".to_string(),
        input: json!({"description": "Check", "prompt": "Check files"}),
    };
    for index in 0..10 {
        let parent = format!("p{index}");
        translator.spawn_subagent(&call(parent.clone()));
        translator
            .subagents
            .get_mut(&parent)
            .unwrap()
            .translator
            .spawn_subagent(&call(format!("child{index}")));
        translator.task_notification(&json!({"tool_use_id": parent, "status": "completed"}));
    }
    assert_eq!(translator.subagents.len(), 10);
    for index in 0..10 {
        translator.task_notification(
            &json!({"tool_use_id": format!("child{index}"), "status": "completed"}),
        );
    }
    assert_eq!(translator.subagents.len(), 8);
    assert_eq!(translator.subagent_ids().len(), 20);
}

#[test]
fn only_the_latest_finished_subagents_stay_in_memory() {
    let mut translator = Translator::new(THREAD.to_string(), cwd());
    begin(&mut translator, &turn("t1", "delegate")).expect("starts");
    let mut threads = Vec::new();
    for index in 0..10 {
        let call = format!("toolu_agent_{index}");
        let spawned = translator
            .translate(&message(json!({
                "type": "assistant", "session_id": THREAD, "uuid": format!("a{index}"),
                "message": {"id": format!("msg_{index}"), "model": "claude-haiku-5-5", "content": [
                    {"type": "tool_use", "id": call, "name": "Agent",
                     "input": {"description": "Look", "prompt": "Run ls", "subagent_type": "general-purpose"}}],
                 "usage": {"input_tokens": 1, "output_tokens": 1}},
            })))
            .events;
        threads.push(
            spawned
                .iter()
                .find_map(|event| match event {
                    ServerNotification::TurnStarted(started) if started.thread_id != THREAD => {
                        Some(started.thread_id.clone())
                    }
                    _ => None,
                })
                .expect("the subagent gets a thread"),
        );
        translator.translate(&message(json!({
            "type": "user", "session_id": THREAD,
            "tool_use_result": {"status": "completed", "agentId": format!("agent{index}")},
            "message": {"content": [{"type": "tool_result", "tool_use_id": call, "content": "done"}]},
        })));
    }

    // The two that finished first are read from their transcripts from now
    // on, as the same threads.
    let ids = translator.subagent_ids();
    assert_eq!(
        (
            translator.subagent_records().len(),
            translator.subagent_record(&threads[0]).is_some(),
            translator.subagent_record(&threads[2]).is_some(),
            translator.released_subagent(&threads[0]),
            translator.released_subagent(&threads[2]),
            ids.len(),
            ids.get("toolu_agent_0"),
        ),
        (8, false, true, true, false, 10, Some(&threads[0]))
    );

    // A session Claude Code stores no transcript of keeps them all.
    let mut side = Translator::new(THREAD.to_string(), cwd()).with_history(Vec::new());
    begin(&mut side, &turn("t1", "delegate")).expect("starts");
    for index in 0..10 {
        let call = format!("toolu_agent_{index}");
        side.translate(&message(json!({
            "type": "assistant", "session_id": THREAD, "uuid": format!("a{index}"),
            "message": {"id": format!("msg_{index}"), "model": "claude-haiku-5-5", "content": [
                {"type": "tool_use", "id": call, "name": "Agent",
                 "input": {"description": "Look", "prompt": "Run ls", "subagent_type": "general-purpose"}}],
             "usage": {"input_tokens": 1, "output_tokens": 1}},
        })));
        side.translate(&message(json!({
            "type": "user", "session_id": THREAD,
            "tool_use_result": {"status": "completed", "agentId": format!("agent{index}")},
            "message": {"content": [{"type": "tool_result", "tool_use_id": call, "content": "done"}]},
        })));
    }
    assert_eq!(side.subagent_records().len(), 10);
}

#[test]
fn background_work_keeps_its_item_running_until_the_task_ends() {
    let output = tempfile::NamedTempFile::new().expect("temp file");
    std::fs::write(output.path(), "ci-finished\n").expect("write output");
    let mut translator = Translator::new(THREAD.to_string(), cwd());
    begin(&mut translator, &turn("t1", "watch")).expect("starts");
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
