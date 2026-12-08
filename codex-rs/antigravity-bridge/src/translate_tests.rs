use super::*;
use codex_app_server_protocol::PatchApplyStatus;
use pretty_assertions::assert_eq;

fn translator() -> Translator {
    Translator::new(
        "thread".to_string(),
        AbsolutePathBuf::from_absolute_path("/workspace/project").unwrap(),
    )
}

fn update(value: serde_json::Value) -> SessionUpdate {
    serde_json::from_value(value).unwrap()
}

fn user(text: &str) -> SessionUpdate {
    update(serde_json::json!({"sessionUpdate": "user_message_chunk",
        "content": {"type": "text", "text": text}}))
}

fn agent(text: &str) -> SessionUpdate {
    update(serde_json::json!({"sessionUpdate": "agent_message_chunk",
        "content": {"type": "text", "text": text}}))
}

fn summary(turns: &[Turn]) -> Vec<Vec<String>> {
    turns
        .iter()
        .map(|turn| {
            turn.items
                .iter()
                .map(|item| match &item.payload {
                    ThreadItemPayload::UserMessage { content, .. } => match &content[0] {
                        UserInput::Text { text, .. } => format!("user: {text}"),
                        other => format!("user: {other:?}"),
                    },
                    ThreadItemPayload::AgentMessage { text, .. } => format!("agent: {text}"),
                    ThreadItemPayload::FileChange { id, status, .. } => {
                        format!("edit {id}: {status:?}")
                    }
                    other => format!("other: {}", other.id()),
                })
                .collect()
        })
        .collect()
}

#[test]
fn rebuilds_turns_from_a_replay() {
    let mut translator = translator();
    translator.begin_replay();
    let replay = [
        user("Read the "),
        user("fixture"),
        update(
            serde_json::json!({"sessionUpdate": "tool_call", "toolCallId": "call_1",
            "kind": "edit", "status": "completed", "content": [{"type": "diff",
            "path": "/workspace/project/fixture.txt", "oldText": "a\n", "newText": "b\n"}]}),
        ),
        agent("Edited "),
        agent("it."),
        user("Thanks"),
        agent("You're welcome."),
    ];
    for update in &replay {
        assert!(translator.update(update).is_empty());
    }
    translator.end_replay();
    let turns = translator.turns();
    assert_eq!(
        summary(&turns),
        [
            vec![
                "user: Read the fixture".to_string(),
                "edit call_1: Completed".to_string(),
                "agent: Edited it.".to_string(),
            ],
            vec![
                "user: Thanks".to_string(),
                "agent: You're welcome.".to_string(),
            ],
        ]
    );
    assert_eq!(
        turns
            .iter()
            .map(|turn| turn.id.as_str())
            .collect::<Vec<_>>(),
        ["thread:t0", "thread:t1"]
    );
    assert_eq!(turns[0].started_at, None);
    assert_eq!(translator.status(), ThreadStatus::Idle);
}

#[test]
fn waits_for_an_edits_diff_before_showing_it() {
    let mut translator = translator();
    let pending = PendingTurn::new(Vec::new(), "client".to_string(), Default::default());
    translator.reserve_turn(&pending).unwrap();
    translator.announce_turn();
    let announced = translator.update(&update(serde_json::json!({"sessionUpdate": "tool_call",
        "toolCallId": "call_1", "kind": "edit", "status": "pending", "title": "File a.txt"})));
    assert!(announced.is_empty());
    let with_diff = translator.update(&update(
        serde_json::json!({"sessionUpdate": "tool_call_update",
        "toolCallId": "call_1", "content": [{"type": "diff", "path": "/workspace/project/a.txt",
        "oldText": "a\n", "newText": "b\n"}]}),
    ));
    assert!(matches!(
        &with_diff[..],
        [ServerNotification::ItemStarted(started)]
            if matches!(&started.item.payload, ThreadItemPayload::FileChange { changes, .. } if changes.len() == 1)
    ));
}

#[test]
fn a_denied_edit_keeps_the_diff_it_proposed() {
    let mut translator = translator();
    let pending = PendingTurn::new(Vec::new(), "client".to_string(), Default::default());
    translator.reserve_turn(&pending).unwrap();
    translator.announce_turn();
    let call: ToolCall = serde_json::from_value(serde_json::json!({"toolCallId": "call_1",
        "kind": "edit", "status": "pending", "title": "File a.txt",
        "content": [{"type": "diff", "path": "/workspace/project/a.txt",
        "oldText": "a\n", "newText": "a\nb\n"}]}))
    .unwrap();
    translator.permission_requested(&call);
    translator.permission_answered("call_1", /*declined*/ true);
    let failed = translator.update(&update(
        serde_json::json!({"sessionUpdate": "tool_call_update",
        "toolCallId": "call_1", "status": "failed",
        "content": [{"type": "content", "content": {"type": "text", "text": "user denied"}}]}),
    ));
    let Some(ServerNotification::ItemCompleted(completed)) = failed.last() else {
        panic!("expected the edit to complete, got {failed:?}");
    };
    let ThreadItemPayload::FileChange {
        changes, status, ..
    } = &completed.item.payload
    else {
        panic!("expected a file change, got {:?}", completed.item.payload);
    };
    assert_eq!(*status, PatchApplyStatus::Declined);
    assert_eq!(
        changes
            .iter()
            .map(|change| (change.path.as_str(), change.diff.contains("+b")))
            .collect::<Vec<_>>(),
        vec![("/workspace/project/a.txt", true)]
    );
}

#[test]
fn reports_the_plan_and_title() {
    let mut translator = translator();
    let pending = PendingTurn::new(Vec::new(), "client".to_string(), Default::default());
    translator.reserve_turn(&pending).unwrap();
    translator.announce_turn();
    let events = translator.update(&update(
        serde_json::json!({"sessionUpdate": "plan", "entries": [
        {"content": "Read", "status": "completed", "priority": "high"},
        {"content": "Edit", "status": "in_progress", "priority": "high"}]}),
    ));
    let [ServerNotification::TurnPlanUpdated(plan)] = &events[..] else {
        panic!("expected a plan, got {events:?}");
    };
    assert_eq!(
        plan.plan,
        [
            TurnPlanStep {
                step: "Read".to_string(),
                status: TurnPlanStepStatus::Completed,
            },
            TurnPlanStep {
                step: "Edit".to_string(),
                status: TurnPlanStepStatus::InProgress,
            },
        ]
    );
    let events = translator.update(&update(
        serde_json::json!({"sessionUpdate": "session_info_update", "title": "Fix the parser"}),
    ));
    let [ServerNotification::ThreadNameUpdated(named)] = &events[..] else {
        panic!("expected a title, got {events:?}");
    };
    assert_eq!(
        named,
        &ThreadNameUpdatedNotification {
            thread_id: "thread".to_string(),
            thread_name: Some("Fix the parser".to_string()),
        }
    );
}
