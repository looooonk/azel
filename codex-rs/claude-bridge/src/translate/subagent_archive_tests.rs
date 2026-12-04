use super::*;
use crate::translate::Translator;
use azel_claude_code::protocol::OutputMessage;
use codex_app_server_protocol::ThreadItem;
use codex_app_server_protocol::TurnStatus;
use codex_utils_absolute_path::AbsolutePathBuf;
use pretty_assertions::assert_eq;
use serde_json::Value;
use serde_json::json;

const SESSION: &str = "7f48aad0-b99f-409d-acf8-023c80ad56c4";

fn cwd() -> AbsolutePathBuf {
    AbsolutePathBuf::try_from(std::path::PathBuf::from("/work")).expect("absolute path")
}

/// A session Claude Code stores no transcript of, so it keeps its own turns.
fn side_chat() -> Translator {
    Translator::new(SESSION.to_string(), cwd()).with_history(Vec::new())
}

fn message(value: Value) -> OutputMessage {
    OutputMessage::parse_line(&value.to_string()).expect("a valid message")
}

/// Has `parent`, the session or the `Agent` call of one of its subagents,
/// start a subagent with the call `call`.
fn spawn(session: &mut Translator, parent: Option<&str>, call: &str) {
    session.translate(&message(json!({
        "type": "assistant", "session_id": SESSION, "uuid": format!("{call}-spawn"), "parent_tool_use_id": parent,
        "message": {"id": format!("spawn_{call}"), "model": "claude-haiku-5-5", "content": [
            {"type": "tool_use", "id": call, "name": "Agent",
             "input": {"description": "Check", "prompt": format!("Task of {call}"), "subagent_type": "general-purpose"}}],
         "usage": {"input_tokens": 1, "output_tokens": 1}},
    })));
}

/// Has a running subagent say something and run a command.
fn work(session: &mut Translator, call: &str) {
    session.translate(&message(json!({
        "type": "assistant", "session_id": SESSION, "uuid": format!("{call}-a"), "parent_tool_use_id": call,
        "message": {"id": format!("msg_{call}"), "model": "claude-haiku-5-5", "content": [
            {"type": "text", "text": format!("Working on {call}")},
            {"type": "tool_use", "id": format!("{call}-bash"), "name": "Bash", "input": {"command": "ls"}}],
         "usage": {"input_tokens": 1, "output_tokens": 1}},
    })));
    session.translate(&message(json!({
        "type": "user", "session_id": SESSION, "parent_tool_use_id": call,
        "message": {"content": [{"type": "tool_result", "tool_use_id": format!("{call}-bash"), "content": "Cargo.toml\nsrc"}]},
    })));
}

/// Returns a subagent's `Agent` call to `parent` with its report.
fn report(session: &mut Translator, parent: Option<&str>, call: &str) {
    session.translate(&message(json!({
        "type": "user", "session_id": SESSION, "parent_tool_use_id": parent,
        "tool_use_result": {"status": "completed", "agentId": format!("agent-{call}")},
        "message": {"content": [{"type": "tool_result", "tool_use_id": call, "content": format!("Report of {call}")}]},
    })));
}

/// Runs a subagent of the session from its task to its report and returns
/// its record as it stood when it finished.
fn run_subagent(session: &mut Translator, call: &str) -> SubagentRecord {
    spawn(session, None, call);
    work(session, call);
    report(session, None, call);
    let thread = session.subagent_ids()[call].clone();
    session
        .subagent_record(&thread)
        .expect("the subagent that finished last is kept")
}

fn item_ids(record: &SubagentRecord) -> Vec<&str> {
    record
        .turns
        .iter()
        .flat_map(|turn| turn.items.iter().map(ThreadItem::id))
        .collect()
}

#[test]
fn a_long_side_chat_keeps_only_its_latest_finished_subagents_in_memory() {
    let mut side = side_chat();
    let finished: Vec<SubagentRecord> = (0..40)
        .map(|index| run_subagent(&mut side, &format!("call{index}")))
        .collect();

    let archive = &side.archived_subagents;
    let file = archive.file.as_ref().expect("one file holds the rest");
    assert_eq!(
        (
            side.subagents.len(),
            archive.entries.len(),
            file.metadata().expect("file size").len(),
        ),
        (8, 32, archive.end)
    );

    // Every one still opens as the same thread with all its turns, in any
    // order, and the session still knows which call started which.
    let reopened: Vec<SubagentRecord> = finished
        .iter()
        .rev()
        .map(|record| {
            side.subagent_record(&record.thread_id)
                .expect("a finished subagent still opens")
        })
        .collect();
    assert_eq!(reopened, finished.iter().rev().cloned().collect::<Vec<_>>());
    assert_eq!(
        item_ids(&finished[0]),
        ["call0:prompt", "msg_call0:0", "call0-bash", "call0:report"]
    );
    let ids = side.subagent_ids();
    assert_eq!(
        (ids.len(), ids.get("call0")),
        (40, Some(&finished[0].thread_id))
    );
}

#[test]
fn archived_subagents_are_listed_without_reading_the_file() {
    let mut side = side_chat();
    let finished: Vec<SubagentRecord> = (0..10)
        .map(|index| run_subagent(&mut side, &format!("call{index}")))
        .collect();

    // What the agent view lists of the two that were archived: when they
    // ran, how they ended, and their reports.
    let listed = |side: &Translator| -> Vec<SubagentRecord> {
        let mut listed = side.subagent_records();
        listed.retain(|record| {
            record.thread_id == finished[0].thread_id || record.thread_id == finished[1].thread_id
        });
        listed
    };
    let outlines = listed(&side);
    let expected: Vec<SubagentRecord> = finished[..2]
        .iter()
        .cloned()
        .map(|mut record| {
            for turn in &mut record.turns {
                turn.items.retain(|item| item.id().ends_with(":report"));
                turn.items_view = TurnItemsView::Summary;
            }
            record
        })
        .collect();
    assert_eq!(outlines, expected);
    assert_eq!(
        (
            side.subagent_records().len(),
            outlines[0].turns[0].status.clone(),
            item_ids(&outlines[0]),
        ),
        (10, TurnStatus::Completed, vec!["call0:report"])
    );

    // With the file's contents gone the listing is unchanged, and opening an
    // archived subagent falls back to what is listed.
    let file = side.archived_subagents.file.as_ref().expect("the archive");
    file.set_len(0).expect("empty the file");
    assert_eq!(listed(&side), expected);
    assert_eq!(
        side.subagent_record(&finished[0].thread_id),
        Some(expected[0].clone())
    );
}

#[test]
fn a_settled_agent_tree_is_archived_whole() {
    let mut side = side_chat();
    let mut parents = Vec::new();
    for index in 0..10 {
        let parent = format!("parent{index}");
        let child = format!("child{index}");
        spawn(&mut side, None, &parent);
        work(&mut side, &parent);
        spawn(&mut side, Some(&parent), &child);
        work(&mut side, &child);
        report(&mut side, None, &parent);
        let thread = side.subagent_ids()[&parent].clone();
        parents.push(side.subagent_record(&thread).expect("the parent is kept"));
    }
    // Every parent finished before its own subagent, which still reports to
    // it. Nothing can be archived yet, so there is no file either.
    assert_eq!(
        (
            side.subagents.len(),
            side.archived_subagents.entries.len(),
            side.archived_subagents.file.is_none(),
        ),
        (10, 0, true)
    );

    // Each child ran in the background and reports when its task ends.
    for index in 0..10 {
        side.task_notification(&json!({
            "tool_use_id": format!("child{index}"), "status": "completed",
            "summary": format!("Report of child{index}"),
        }));
    }

    let archived: Vec<&str> = side
        .archived_subagents
        .outlines()
        .map(|record| record.path.as_str())
        .collect();
    assert_eq!(
        (side.subagents.len(), archived),
        (
            8,
            vec![
                "/root/general_purpose_1",
                "/root/general_purpose_1/general_purpose_1",
                "/root/general_purpose_2",
                "/root/general_purpose_2/general_purpose_1",
            ]
        )
    );
    assert_eq!(
        side.subagent_record(&parents[0].thread_id),
        Some(parents[0].clone())
    );
    let child = side.subagent_ids()["child0"].clone();
    let child = side.subagent_record(&child).expect("the child still opens");
    assert_eq!(
        (
            child.parent_thread_id.as_str(),
            child.turns[0].status.clone(),
            item_ids(&child),
        ),
        (
            parents[0].thread_id.as_str(),
            TurnStatus::Completed,
            vec![
                "child0:prompt",
                "msg_child0:0",
                "child0-bash",
                "child0:report"
            ]
        )
    );
    assert_eq!(
        (side.subagent_records().len(), side.subagent_ids().len()),
        (20, 20)
    );
}

#[test]
fn subagents_stay_in_memory_while_the_archive_cannot_be_written() {
    let mut side = side_chat();
    let read_only = tempfile::NamedTempFile::new().expect("temp file");
    side.archived_subagents.file =
        Some(std::fs::File::open(read_only.path()).expect("read-only handle"));

    let mut finished: Vec<SubagentRecord> = (0..9)
        .map(|index| run_subagent(&mut side, &format!("call{index}")))
        .collect();
    assert_eq!(
        (
            side.subagents.len(),
            side.archived_subagents.entries.len(),
            side.subagent_record(&finished[0].thread_id),
        ),
        (9, 0, Some(finished[0].clone()))
    );

    // Once the file can be written, the next subagent to finish moves every
    // one past the limit out, oldest first.
    side.archived_subagents.file = Some(tempfile::tempfile().expect("anonymous file"));
    finished.push(run_subagent(&mut side, "call9"));
    let archived: Vec<&str> = side
        .archived_subagents
        .outlines()
        .map(|record| record.thread_id.as_str())
        .collect();
    assert_eq!(
        (side.subagents.len(), archived),
        (
            8,
            vec![
                finished[0].thread_id.as_str(),
                finished[1].thread_id.as_str()
            ]
        )
    );
    assert_eq!(
        side.subagent_record(&finished[1].thread_id),
        Some(finished[1].clone())
    );
}

#[test]
fn a_stored_session_archives_nothing() {
    let mut session = Translator::new(SESSION.to_string(), cwd());
    let finished: Vec<SubagentRecord> = (0..10)
        .map(|index| run_subagent(&mut session, &format!("call{index}")))
        .collect();

    // Claude Code's transcripts hold the two that are no longer kept.
    assert_eq!(
        (
            session.subagents.len(),
            session.archived_subagents.entries.len(),
            session.archived_subagents.file.is_none(),
            session.subagent_record(&finished[0].thread_id),
            session.released_subagent(&finished[0].thread_id),
        ),
        (8, 0, true, None, true)
    );
}
