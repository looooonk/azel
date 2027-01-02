use super::*;
use crate::AntigravitySettings;
use azel_antigravity::protocol::ToolCall;
use codex_app_server_protocol::CommandExecutionStatus;
use codex_app_server_protocol::ThreadItem;
use codex_utils_absolute_path::AbsolutePathBuf;
use pretty_assertions::assert_eq;

fn translator() -> Translator {
    Translator::new(
        "thread".to_string(),
        AbsolutePathBuf::from_absolute_path("/workspace/project").unwrap(),
    )
}

fn message(text: &str) -> PendingTurn {
    let input = vec![UserInput::Text {
        text: text.to_string(),
        text_elements: Vec::new(),
    }];
    PendingTurn::new(input, text.to_string(), AntigravitySettings::default())
}

/// A translator running a turn with `steers` sent into it and `queued`
/// waiting behind it.
fn running(steers: &[PendingTurn], queued: &[PendingTurn]) -> Translator {
    let mut translator = translator();
    translator.reserve_turn(&message("first")).unwrap();
    translator.announce_turn();
    // Queued first, so the order does not come from when messages were sent.
    for pending in queued {
        translator.enqueue(pending.clone());
    }
    for pending in steers {
        translator.steer(pending.clone()).unwrap();
    }
    translator
}

fn stopped_for(reason: &str) -> Result<PromptResponse, AntigravityError> {
    Ok(PromptResponse {
        stop_reason: reason.to_string(),
        usage: None,
    })
}

fn methods(events: &[ServerNotification]) -> Vec<String> {
    events
        .iter()
        .map(|event| {
            let value = serde_json::to_value(event).unwrap();
            value["method"].as_str().unwrap().to_string()
        })
        .collect()
}

fn queued(translator: &Translator) -> Vec<PendingTurn> {
    translator.queued().cloned().collect()
}

fn item_ids(turn: &Turn) -> Vec<&str> {
    turn.items.iter().map(ThreadItem::id).collect()
}

#[test]
fn a_reserved_turn_cannot_be_seen_steered_or_stopped_until_announced() {
    let mut translator = translator();
    let id = translator.reserve_turn(&message("first")).unwrap();
    assert_eq!(translator.reserve_turn(&message("second")), None);
    assert!(translator.is_busy());
    assert_eq!(translator.status(), ThreadStatus::Idle);
    assert!(translator.turns().is_empty());
    assert_eq!(translator.running_turn_id(), None);
    let steer = message("steer");
    assert_eq!(translator.steer(steer.clone()), Err(steer));
    assert_eq!(translator.mark_interrupted(), None);

    assert_eq!(
        methods(&translator.announce_turn()),
        [
            "turn/started",
            "thread/status/changed",
            "turn/modelActivity",
            "item/started",
            "item/completed",
        ]
    );
    assert_eq!(translator.running_turn_id(), Some(id.as_str()));
    // Too late to give it up or to announce it again.
    assert!(translator.abandon_turn(&id).is_empty());
    assert!(translator.announce_turn().is_empty());
    assert_eq!(translator.running_turn_id(), Some(id.as_str()));
}

#[test]
fn an_abandoned_turn_gives_back_its_id_and_its_place_in_the_queue() {
    let mut translator = translator();
    let (first, second) = (message("first"), message("second"));
    translator.enqueue(first.clone());
    translator.enqueue(second.clone());
    assert_eq!(translator.reserve_next_queued(), Some(first.clone()));
    assert_eq!(queued(&translator), std::slice::from_ref(&second));
    let id = translator.reserved_turn_id().unwrap().to_string();

    assert!(translator.abandon_turn("another turn").is_empty());
    assert!(translator.is_busy());
    assert_eq!(
        methods(&translator.abandon_turn(&id)),
        ["thread/queue/changed"]
    );
    assert!(!translator.is_busy());
    assert_eq!(queued(&translator), [first.clone(), second.clone()]);

    // A turn that never was in the queue does not join it.
    assert_eq!(translator.reserve_turn(&message("third")), Some(id));
    assert!(translator.abandon_reserved().is_empty());
    assert!(!translator.is_busy());
    assert_eq!(queued(&translator), [first, second]);
}

#[test]
fn a_turn_takes_its_steers_in_order_before_the_next_queued_turn() {
    let steers = [message("steer a"), message("steer b")];
    let next = message("next");
    let mut translator = running(&steers, std::slice::from_ref(&next));
    for steer in steers {
        let returned = translator.prompt_returned(&stopped_for("end_turn"));
        assert_eq!(returned.send, Some(Send::Steer(steer.clone())));
        assert!(returned.events.is_empty());
        translator.announce_message(steer);
    }

    let returned = translator.prompt_returned(&stopped_for("end_turn"));
    assert_eq!(returned.send, Some(Send::Queued(next)));
    // The session goes straight to the next turn, so it is not reported idle.
    assert_eq!(
        methods(&returned.events),
        ["thread/tokenUsage/updated", "turn/completed"]
    );
    assert_eq!(translator.reserved_turn_id(), Some("thread:t1"));
    let turns = translator.turns();
    assert_eq!(turns.len(), 1);
    assert_eq!(turns[0].status, TurnStatus::Completed);
    assert_eq!(
        item_ids(&turns[0]),
        ["thread:t0:user", "thread:t0:user1", "thread:t0:user2"]
    );
}

#[test]
fn unsent_steers_lead_the_queue_after_an_interrupted_turn() {
    let (a, b, next) = (message("steer a"), message("steer b"), message("next"));
    let mut translator = running(&[a.clone(), b.clone()], std::slice::from_ref(&next));
    assert_eq!(translator.mark_interrupted(), Some(Vec::new()));
    // Antigravity may finish its reply before the stop reaches it.
    let returned = translator.prompt_returned(&stopped_for("end_turn"));
    assert_eq!(returned.send, Some(Send::Queued(a)));
    assert_eq!(
        methods(&returned.events),
        [
            "thread/tokenUsage/updated",
            "turn/completed",
            "thread/queue/changed",
        ]
    );
    assert_eq!(translator.turns()[0].status, TurnStatus::Interrupted);
    assert_eq!(queued(&translator), [b, next]);
}

#[test]
fn a_failed_turn_keeps_its_steers_and_the_queue_for_the_user() {
    let (steer, next) = (message("steer"), message("next"));
    let mut translator = running(std::slice::from_ref(&steer), std::slice::from_ref(&next));
    let returned = translator.prompt_returned(&Err(AntigravityError::Closed { stderr: None }));
    assert_eq!(returned.send, None);
    assert_eq!(
        methods(&returned.events),
        [
            "error",
            "thread/tokenUsage/updated",
            "turn/completed",
            "thread/queue/changed",
            "thread/status/changed",
        ]
    );
    assert!(!translator.is_busy());
    assert_eq!(translator.turns()[0].status, TurnStatus::Failed);
    assert_eq!(queued(&translator), [steer, next]);
}

#[test]
fn stopping_a_turn_settles_its_unfinished_tools() {
    let mut translator = running(&[], &[]);
    for id in ["declined", "waiting"] {
        let call: ToolCall = serde_json::from_value(serde_json::json!({
            "toolCallId": id, "kind": "execute", "status": "pending", "title": "ls"
        }))
        .unwrap();
        translator.permission_requested(&call);
    }
    translator.permission_answered("declined", /*declined*/ true);
    assert_eq!(
        translator.mark_interrupted(),
        Some(vec!["waiting".to_string()])
    );

    let returned = translator.prompt_returned(&stopped_for("cancelled"));
    assert_eq!(
        methods(&returned.events),
        [
            "item/completed",
            "item/completed",
            "thread/tokenUsage/updated",
            "turn/completed",
            "thread/status/changed",
        ]
    );
    let turns = translator.turns();
    let statuses: Vec<_> = turns[0]
        .items
        .iter()
        .filter_map(|item| match &item.payload {
            ThreadItemPayload::CommandExecution { id, status, .. } => {
                Some((id.as_str(), status.clone()))
            }
            _ => None,
        })
        .collect();
    assert_eq!(
        statuses,
        [
            ("declined", CommandExecutionStatus::Declined),
            ("waiting", CommandExecutionStatus::Failed),
        ]
    );
}
