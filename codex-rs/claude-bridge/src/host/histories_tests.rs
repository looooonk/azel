use super::*;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::TurnStatus;
use codex_app_server_protocol::UserInput;
use pretty_assertions::assert_eq;
use serde_json::Value;
use serde_json::json;
use std::fs;

const SESSION: &str = "7f48aad0-b99f-409d-acf8-023c80ad56c4";
const AGENT: &str = "a9f19e911a0fc993e";

fn cwd() -> AbsolutePathBuf {
    AbsolutePathBuf::try_from(PathBuf::from("/work")).expect("absolute path")
}

fn agents() -> AgentThreads {
    AgentThreads::new(SESSION, HashMap::new())
}

fn prompt(uuid: &str, parent: Option<&str>, text: &str) -> Value {
    json!({"type": "user", "uuid": uuid, "parentUuid": parent, "sessionId": SESSION,
           "cwd": "/work", "timestamp": "2026-12-01T10:00:00Z",
           "message": {"role": "user", "content": text}})
}

fn reply(uuid: &str, parent: &str, text: &str) -> Value {
    json!({"type": "assistant", "uuid": uuid, "parentUuid": parent,
           "timestamp": "2026-12-01T10:00:01Z",
           "message": {"id": format!("msg_{uuid}"), "model": "claude-haiku-5-5",
                       "content": [{"type": "text", "text": text}]}})
}

/// A session that ran one subagent, and that subagent's own transcript.
fn delegation() -> (Vec<Value>, Vec<Value>) {
    let session = vec![
        prompt("u1", None, "Delegate it"),
        json!({"type": "assistant", "uuid": "a1", "parentUuid": "u1", "message": {"content": [
            {"type": "tool_use", "id": "toolu_agent", "name": "Agent",
             "input": {"description": "Read the file", "prompt": "Read calc.py"}}]}}),
        json!({"type": "user", "uuid": "r1", "parentUuid": "a1",
               "toolUseResult": {"status": "completed", "agentId": AGENT},
               "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_agent",
                                        "content": "It defines add."}]}}),
    ];
    let subagent = vec![
        json!({"type": "user", "uuid": "s1", "parentUuid": null, "isSidechain": true,
               "agentId": AGENT, "message": {"role": "user", "content": "Read calc.py"}}),
        json!({"type": "assistant", "uuid": "s2", "parentUuid": "s1", "isSidechain": true,
               "agentId": AGENT, "message": {"content": [{"type": "text", "text": "It defines add."}]}}),
    ];
    (session, subagent)
}

fn lines(records: &[Value]) -> String {
    records.iter().map(|record| format!("{record}\n")).collect()
}

/// The prompt and replies of each turn.
fn shown(history: &History) -> Vec<String> {
    let text = |item: &codex_app_server_protocol::ThreadItem| match &item.payload {
        ThreadItemPayload::UserMessage { content, .. } => match content.as_slice() {
            [UserInput::Text { text, .. }] => Some(text.clone()),
            _ => None,
        },
        ThreadItemPayload::AgentMessage { text, .. } => Some(text.clone()),
        _ => None,
    };
    let turn = |turn: &codex_app_server_protocol::Turn| {
        let texts: Vec<String> = turn.items.iter().filter_map(text).collect();
        texts.join(" / ")
    };
    history.turns.iter().map(turn).collect()
}

fn kept(histories: &Histories) -> Vec<String> {
    let slots = lock(&histories.slots);
    let name = |path: &PathBuf| {
        path.file_stem()
            .map(|stem| stem.to_string_lossy().into_owned())
    };
    let mut names: Vec<String> = slots.by_transcript.keys().filter_map(name).collect();
    names.sort();
    names
}

#[cfg(unix)]
fn forbid_reading(path: &Path) {
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(path, fs::Permissions::from_mode(0o000)).expect("change permissions");
}

#[cfg(unix)]
#[test]
fn an_unchanged_transcript_is_not_opened_again() {
    let dir = tempfile::tempdir().expect("tempdir");
    let session = dir.path().join(format!("{SESSION}.jsonl"));
    let subagent = dir.path().join(format!("agent-{AGENT}.jsonl"));
    let (session_records, subagent_records) = delegation();
    fs::write(&session, lines(&session_records)).expect("write session");
    fs::write(&subagent, lines(&subagent_records)).expect("write subagent");
    let histories = Histories::default();
    let read = || {
        (
            histories
                .session(&session, agents(), &cwd(), || None)
                .expect("read session"),
            histories
                .subagent(&subagent, &cwd())
                .expect("read subagent"),
        )
    };

    let first = read();
    // Opening either transcript now fails, so only a read that opens neither
    // can succeed.
    forbid_reading(&session);
    forbid_reading(&subagent);
    let again = read();

    assert_eq!(
        (shown(&first.0.1), shown(&first.1), &again),
        (
            vec!["Delegate it".to_string()],
            vec!["Read calc.py / It defines add.".to_string()],
            &first
        )
    );
}

#[test]
fn a_transcript_that_grew_is_read_from_where_the_last_read_ended() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join(format!("{SESSION}.jsonl"));
    let attachment = json!({"type": "attachment", "uuid": "t1", "parentUuid": "a1",
        "attachment": {"type": "file", "content": "x".repeat(70 * 1024)}});
    let written = lines(&[
        prompt("u1", None, "First"),
        reply("a1", "u1", "One."),
        attachment,
    ]);
    fs::write(&path, &written).expect("write");
    let read = |histories: &Histories| {
        let (thread, history) = histories
            .session(&path, agents(), &cwd(), || None)
            .expect("read");
        (thread.preview, shown(&history))
    };
    let histories = Histories::default();
    let first = read(&histories);

    // Claude Code only rewrites the end of a transcript, so a change this far
    // from the end is not looked for. Here it shows what was read again.
    let grown = written.replacen("First", "FIRST", 1) + &lines(&[prompt("u2", Some("t1"), "Next")]);
    fs::write(&path, grown).expect("grow");
    let appended = read(&histories);
    let whole = read(&Histories::default());

    let turns = |turns: &[&str]| turns.iter().map(ToString::to_string).collect::<Vec<_>>();
    assert_eq!(
        (first, appended, whole),
        (
            ("First".to_string(), turns(&["First / One."])),
            ("First".to_string(), turns(&["First / One.", "Next"])),
            ("FIRST".to_string(), turns(&["FIRST / One.", "Next"])),
        )
    );
}

#[test]
fn a_rewind_or_a_rewrite_builds_the_turns_again() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join(format!("{SESSION}.jsonl"));
    let read = |histories: &Histories| {
        histories
            .session(&path, agents(), &cwd(), || None)
            .expect("read")
    };
    let mut records = vec![
        prompt("u1", None, "First"),
        reply("a1", "u1", "One."),
        prompt("u2", Some("a1"), "Second"),
        reply("a2", "u2", "Two."),
    ];
    fs::write(&path, lines(&records)).expect("write");
    let histories = Histories::default();
    let first = shown(&read(&histories).1);

    // The user goes back to the first reply and asks something else.
    records.extend([
        prompt("u3", Some("a1"), "Second, reworded"),
        reply("a3", "u3", "Again."),
    ]);
    fs::write(&path, lines(&records)).expect("append");
    let rewound = (read(&histories), read(&Histories::default()));

    // Claude Code cuts the last record out of the file and writes another.
    records.pop();
    records.push(reply("a4", "u3", "Once more, at length."));
    fs::write(&path, lines(&records)).expect("rewrite");
    let rewritten = (read(&histories), read(&Histories::default()));

    let turns = |turns: &[&str]| turns.iter().map(ToString::to_string).collect::<Vec<_>>();
    assert_eq!(
        (first, shown(&rewound.0.1), shown(&rewritten.0.1)),
        (
            turns(&["First / One.", "Second / Two."]),
            turns(&["First / One.", "Second, reworded / Again."]),
            turns(&["First / One.", "Second, reworded / Once more, at length."]),
        )
    );
    // The thread and every turn match a first read of the same file.
    assert_eq!((&rewound.0, &rewritten.0), (&rewound.1, &rewritten.1));
}

#[test]
fn turns_are_built_again_for_another_view() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join(format!("{SESSION}.jsonl"));
    fs::write(&path, lines(&delegation().0)).expect("write");
    let histories = Histories::default();
    let read = |histories: &Histories, live: &[(&str, &str)]| {
        let live = live
            .iter()
            .map(|(call, thread)| (call.to_string(), thread.to_string()))
            .collect();
        histories
            .session(&path, AgentThreads::new(SESSION, live), &cwd(), || None)
            .expect("read")
            .1
    };

    // While the session is open its subagent has the thread the session gave
    // it. Once it is closed, the subagent opens from its stored transcript.
    let open = read(&histories, &[("toolu_agent", "live-thread")]);
    let closed = read(&histories, &[]);

    let threads = |history: &History| -> Vec<String> {
        let ids = history.agents.iter().map(|agent| agent.thread_id.clone());
        ids.collect()
    };
    assert_eq!(threads(&open), vec!["live-thread".to_string()]);
    assert_eq!(closed, read(&Histories::default(), &[]));
    assert_ne!(threads(&closed), threads(&open));
}

#[test]
fn the_turn_a_session_is_running_is_asked_on_every_read() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join(format!("{SESSION}.jsonl"));
    let call = json!({"type": "assistant", "uuid": "a1", "parentUuid": "u1", "message": {"content": [
        {"type": "tool_use", "id": "toolu_1", "name": "Bash", "input": {"command": "sleep 9"}}]}});
    fs::write(&path, lines(&[prompt("u1", None, "Wait"), call])).expect("write");
    let histories = Histories::default();
    let status = |running: Option<&str>| {
        let running = running.map(str::to_string);
        let (_, history) = histories
            .session(&path, agents(), &cwd(), || running)
            .expect("read");
        let statuses: Vec<TurnStatus> = history.turns.into_iter().map(|turn| turn.status).collect();
        statuses
    };

    assert_eq!(
        (status(Some("u1")), status(None), status(Some("u1"))),
        (
            vec![TurnStatus::InProgress],
            vec![TurnStatus::Interrupted],
            vec![TurnStatus::InProgress],
        )
    );
}

#[test]
fn the_transcripts_read_longest_ago_make_room() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = |name: &str| dir.path().join(format!("{name}.jsonl"));
    for name in ["a", "b", "c"] {
        let records = [prompt("u1", None, "First"), reply("a1", "u1", "One.")];
        fs::write(path(name), lines(&records)).expect("write");
    }
    let read = |histories: &Histories, name: &str| {
        histories.subagent(&path(name), &cwd()).expect("read");
        kept(histories)
    };
    let weight = {
        let histories = Histories::default();
        read(&histories, "a");
        lock(&histories.slots).by_transcript[&path("a")].weight
    };

    let two = Histories::with_budget(weight * 2);
    let filled = [read(&two, "a"), read(&two, "b"), read(&two, "c")];
    let reused = [read(&two, "b"), read(&two, "a")];
    // A transcript that outweighs the budget alone is kept while it is the
    // one being read.
    let none = Histories::with_budget(/*budget*/ 1);
    let alone = [read(&none, "a"), read(&none, "b")];

    let names = |names: &[&str]| names.iter().map(ToString::to_string).collect::<Vec<_>>();
    assert_eq!(
        (weight > 0, filled, reused, alone),
        (
            true,
            [names(&["a"]), names(&["a", "b"]), names(&["b", "c"])],
            [names(&["b", "c"]), names(&["a", "b"])],
            [names(&["a"]), names(&["b"])],
        )
    );
}

#[test]
fn nothing_is_kept_for_a_transcript_that_cannot_be_read() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join(format!("{SESSION}.jsonl"));
    let histories = Histories::default();
    let read = || {
        let read = histories.session(&path, agents(), &cwd(), || None);
        (
            read.map(|(_, history)| shown(&history))
                .map_err(|error| error.kind()),
            kept(&histories),
        )
    };

    let missing = read();
    fs::write(&path, lines(&[prompt("u1", None, "First")])).expect("write");
    let stored = read();
    fs::remove_file(&path).expect("delete");
    let deleted = read();

    assert_eq!(
        (missing, stored, deleted),
        (
            (Err(io::ErrorKind::NotFound), Vec::new()),
            (Ok(vec!["First".to_string()]), vec![SESSION.to_string()]),
            (Err(io::ErrorKind::NotFound), Vec::new()),
        )
    );
}

#[cfg(unix)]
#[tokio::test]
async fn polling_a_session_and_its_subagents_opens_no_unchanged_transcript() {
    let claude = crate::host::test_support::FakeClaude::new();
    let session = claude.transcript(SESSION);
    let subagent = session
        .with_extension("")
        .join("subagents")
        .join(format!("agent-{AGENT}.jsonl"));
    let (session_records, subagent_records) = delegation();
    fs::create_dir_all(subagent.parent().expect("folder")).expect("create folder");
    fs::write(&session, lines(&session_records)).expect("write session");
    fs::write(&subagent, lines(&subagent_records)).expect("write subagent");
    // What the Agents view asks for every few seconds.
    let poll = || async {
        let thread = claude
            .host
            .read_thread(SESSION, claude.cwd())
            .await
            .expect("read session");
        let subagents = claude.host.subagent_threads(SESSION).await;
        let subagents: Vec<_> = subagents.into_iter().map(|agent| agent.turns).collect();
        (thread.turns, subagents)
    };

    let first = poll().await;
    forbid_reading(&session);
    forbid_reading(&subagent);
    let again = poll().await;

    assert_eq!((first.1.len(), &again), (1, &first));
}

#[test]
fn metadata_only_histories_also_have_a_cache_limit() {
    let histories = Histories::default();
    for i in 0..=MAX_TRANSCRIPTS {
        let path = PathBuf::from(format!("empty-{i}"));
        histories.read(&path, |_| Ok(())).unwrap();
    }
    let slots = lock(&histories.slots);
    assert_eq!(slots.by_transcript.len(), MAX_TRANSCRIPTS);
    assert!(!slots.by_transcript.contains_key(Path::new("empty-0")));
}
