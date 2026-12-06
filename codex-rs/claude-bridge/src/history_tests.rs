use super::agents::stored_agent_thread_id;
use super::*;
use codex_app_server_protocol::UserInput;
use pretty_assertions::assert_eq;
use serde_json::json;

fn cwd() -> AbsolutePathBuf {
    AbsolutePathBuf::try_from(std::path::PathBuf::from("/work")).expect("absolute path")
}

fn session() -> Transcript {
    Transcript::Session(AgentThreads::new(
        "7f48aad0-b99f-409d-acf8-023c80ad56c4",
        HashMap::new(),
    ))
}

fn session_history(records: &[Value]) -> History {
    HistoryReader::read(session(), cwd(), records).history(Tail::Settled)
}

/// What each turn shows: its prompt, replies, and tool output, as text.
fn shown(history: &History) -> Vec<Vec<String>> {
    let text = |item: &ThreadItem| match &item.payload {
        ThreadItemPayload::UserMessage { content, .. } => match content.as_slice() {
            [UserInput::Text { text, .. }] => format!("user: {text}"),
            other => format!("user: {other:?}"),
        },
        ThreadItemPayload::AgentMessage { text, .. } => format!("reply: {text}"),
        ThreadItemPayload::CommandExecution {
            command,
            aggregated_output,
            ..
        } => format!(
            "command: {command} -> {}",
            aggregated_output.as_deref().unwrap_or("?")
        ),
        ThreadItemPayload::ContextCompaction { .. } => "compacted".to_string(),
        other => format!("{other:?}"),
    };
    history
        .turns
        .iter()
        .map(|turn| turn.items.iter().map(text).collect())
        .collect()
}

fn prompt(uuid: &str, parent: Option<&str>, text: &str) -> Value {
    json!({"type": "user", "uuid": uuid, "parentUuid": parent, "message": {"content": text}})
}

fn reply(uuid: &str, parent: &str, text: &str) -> Value {
    json!({"type": "assistant", "uuid": uuid, "parentUuid": parent,
           "message": {"id": format!("msg_{uuid}"), "content": [{"type": "text", "text": text}]}})
}

fn payloads(turn: &Turn) -> Vec<ThreadItemPayload> {
    turn.items.iter().map(|item| item.payload.clone()).collect()
}

#[test]
fn a_prompt_starts_a_turn_that_holds_its_reply_and_tools() {
    let records = [
        json!({"type": "user", "uuid": "u1", "timestamp": "2026-11-29T10:00:00Z",
               "message": {"role": "user", "content": "What does calc.py do?"}}),
        json!({"type": "user", "uuid": "meta", "isMeta": true,
               "message": {"role": "user", "content": "<system-reminder>context</system-reminder>"}}),
        json!({"type": "assistant", "uuid": "a1", "timestamp": "2026-11-29T10:00:02Z",
               "message": {"model": "claude-haiku-5-5", "content": [
                   {"type": "text", "text": "Let me read it."},
                   {"type": "tool_use", "id": "toolu_1", "name": "Read", "input": {"file_path": "/work/calc.py"}}]}}),
        json!({"type": "user", "uuid": "r1", "toolUseResult": {"type": "text"},
               "message": {"role": "user", "content": [
                   {"type": "tool_result", "tool_use_id": "toolu_1", "content": "def add(a, b): ...", "is_error": false}]}}),
        json!({"type": "assistant", "uuid": "a2", "timestamp": "2026-11-29T10:00:05Z",
               "message": {"content": [{"type": "text", "text": "It adds two numbers."}]}}),
    ];
    let history = session_history(&records);

    assert_eq!(history.turns.len(), 1);
    let turn = &history.turns[0];
    assert_eq!(
        (turn.id.as_str(), turn.started_at, turn.status.clone()),
        ("u1", Some(1_795_946_400), TurnStatus::Completed)
    );
    let items = payloads(turn);
    assert_eq!(items.len(), 4);
    assert_eq!(
        items[0],
        ThreadItemPayload::UserMessage {
            id: "u1".to_string(),
            client_id: None,
            content: vec![UserInput::Text {
                text: "What does calc.py do?".to_string(),
                text_elements: Vec::new(),
            }],
        }
    );
    assert_eq!(
        items[1],
        agent_message("a1:0".to_string(), "Let me read it.".to_string())
    );
    let ThreadItemPayload::CommandExecution {
        status,
        aggregated_output,
        ..
    } = &items[2]
    else {
        panic!("the read should be an exploration command");
    };
    assert_eq!(
        (status, aggregated_output.as_deref()),
        (
            &codex_app_server_protocol::CommandExecutionStatus::Completed,
            Some("def add(a, b): ...")
        )
    );
    assert_eq!(
        items[3],
        agent_message("a2:0".to_string(), "It adds two numbers.".to_string())
    );
}

#[test]
fn slash_commands_show_as_typed_and_their_output_is_hidden() {
    let records = [
        json!({"type": "user", "uuid": "u1",
               "message": {"content": "<command-name>/compact</command-name>\n<command-args>focus on tests</command-args>"}}),
        json!({"type": "user", "uuid": "u2",
               "message": {"content": "<local-command-stdout>Compacted</local-command-stdout>"}}),
        json!({"type": "system", "subtype": "compact_boundary", "uuid": "c1"}),
    ];
    let history = session_history(&records);
    assert_eq!(history.turns.len(), 1);
    let items = payloads(&history.turns[0]);
    assert_eq!(
        items,
        vec![
            ThreadItemPayload::UserMessage {
                id: "u1".to_string(),
                client_id: None,
                content: vec![UserInput::Text {
                    text: "/compact focus on tests".to_string(),
                    text_elements: Vec::new(),
                }],
            },
            ThreadItemPayload::ContextCompaction {
                id: "c1".to_string()
            },
        ]
    );
}

#[test]
fn a_subagent_call_spawns_a_thread_with_a_stable_id() {
    let records = [
        json!({"type": "user", "uuid": "u1", "message": {"content": "Delegate it"}}),
        json!({"type": "assistant", "uuid": "a1", "message": {"content": [
            {"type": "tool_use", "id": "toolu_agent", "name": "Agent",
             "input": {"description": "Read the file", "prompt": "Read calc.py", "subagent_type": "Explore"}}]}}),
        json!({"type": "user", "uuid": "r1",
               "toolUseResult": {"status": "completed", "agentId": "a9f19e911a0fc993e", "resolvedModel": "claude-haiku-5-5"},
               "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_agent", "content": "It defines add."}]}}),
        json!({"type": "assistant", "uuid": "side", "isSidechain": true, "message": {"content": [{"type": "text", "text": "inside"}]}}),
    ];
    let history = session_history(&records);
    let thread_id =
        stored_agent_thread_id("7f48aad0-b99f-409d-acf8-023c80ad56c4", "a9f19e911a0fc993e");

    assert_eq!(
        history.agents,
        vec![StoredAgent {
            thread_id: thread_id.clone(),
            agent_id: "a9f19e911a0fc993e".to_string(),
            kind: "Explore".to_string(),
            name: "Read the file".to_string(),
            model: Some("claude-haiku-5-5".to_string()),
        }]
    );
    let items = payloads(&history.turns[0]);
    let ThreadItemPayload::CollabAgentToolCall {
        receiver_thread_ids,
        status,
        model,
        prompt,
        ..
    } = &items[1]
    else {
        panic!("the Agent call should spawn a subagent");
    };
    assert_eq!(
        (
            receiver_thread_ids,
            status,
            model.as_deref(),
            prompt.as_deref()
        ),
        (
            &vec![thread_id.clone()],
            &CollabAgentToolCallStatus::Completed,
            Some("claude-haiku-5-5"),
            Some("Read calc.py")
        )
    );
    // The agent view names the subagent by its path once it has finished.
    assert_eq!(
        items[2],
        ThreadItemPayload::SubAgentActivity {
            model: Some("claude-haiku-5-5".to_string()),
            reasoning_effort: None,
            id: "toolu_agent:finished".to_string(),
            kind: SubAgentActivityKind::Completed,
            agent_thread_id: thread_id.clone(),
            agent_path: "/root/explore_1".to_string(),
        }
    );
    // Sidechain records belong to the subagent's own transcript.
    assert_eq!(items.len(), 3);
    // The same subagent always gets the same thread ID.
    assert_eq!(
        thread_id,
        stored_agent_thread_id("7f48aad0-b99f-409d-acf8-023c80ad56c4", "a9f19e911a0fc993e")
    );
    assert!(codex_protocol::ThreadId::from_string(&thread_id).is_ok());
}

#[test]
fn a_call_without_a_result_was_interrupted() {
    let records = [
        json!({"type": "user", "uuid": "u1", "message": {"content": "Run it"}}),
        json!({"type": "assistant", "uuid": "a1", "message": {"content": [
            {"type": "tool_use", "id": "toolu_1", "name": "Bash", "input": {"command": "sleep 100"}}]}}),
    ];
    let history = session_history(&records);
    let ThreadItemPayload::CommandExecution { status, .. } = &history.turns[0].items[1].payload
    else {
        panic!("expected a command");
    };
    assert_eq!(
        status,
        &codex_app_server_protocol::CommandExecutionStatus::Failed
    );
}

#[test]
fn a_prompt_that_starts_with_markup_is_still_a_prompt() {
    let records = [
        json!({"type": "user", "uuid": "u1", "message": {"content": "<html> Please explain"}}),
        json!({"type": "user", "uuid": "u2",
               "message": {"content": "<local-command-stdout>done</local-command-stdout>"}}),
    ];
    let history = session_history(&records);

    assert_eq!(
        history.turns.iter().map(payloads).collect::<Vec<_>>(),
        vec![vec![ThreadItemPayload::UserMessage {
            id: "u1".to_string(),
            client_id: None,
            content: vec![UserInput::Text {
                text: "<html> Please explain".to_string(),
                text_elements: Vec::new(),
            }],
        }]]
    );
}

#[test]
fn a_typed_prompt_is_kept_when_generated_blocks_surround_it() {
    let records = [
        json!({"type": "user", "uuid": "u1", "message": {"content": [
            {"type": "text", "text": "<ide_opened_file>The user opened a.rs</ide_opened_file>"},
            {"type": "text", "text": "fix the bug"},
            {"type": "text", "text": "<system-reminder>be brief</system-reminder>"},
            {"type": "text", "text": "and add a test"}]}}),
        json!({"type": "user", "uuid": "u2", "message": {"content": "<bash-input>ls</bash-input>"}}),
        json!({"type": "user", "uuid": "u3",
               "message": {"content": "<bash-stdout>a.rs</bash-stdout><bash-stderr></bash-stderr>"}}),
        json!({"type": "user", "uuid": "u4", "message": {"content": [
            {"type": "text", "text": "<ide_selection>fn main() {}</ide_selection>"},
            {"type": "text", "text": "<command-message>review</command-message>\n<command-name>/review</command-name>\n<command-args>a.rs</command-args>"}]}}),
        json!({"type": "user", "uuid": "u5",
               "message": {"content": "What does <command-name>x</command-name> mean in a transcript?"}}),
    ];
    let history = session_history(&records);

    let prompts: Vec<_> = history.turns.iter().map(payloads).collect();
    let prompt = |id: &str, text: &str| {
        vec![ThreadItemPayload::UserMessage {
            id: id.to_string(),
            client_id: None,
            content: vec![UserInput::Text {
                text: text.to_string(),
                text_elements: Vec::new(),
            }],
        }]
    };
    assert_eq!(
        prompts,
        vec![
            prompt("u1", "fix the bug\nand add a test"),
            prompt("u4", "/review a.rs"),
            prompt(
                "u5",
                "What does <command-name>x</command-name> mean in a transcript?"
            ),
        ]
    );
}

#[test]
fn a_reopened_chat_follows_the_branch_the_user_kept() {
    // The user rewound to the first prompt's reply and asked something else,
    // then had the second answer regenerated.
    let records = [
        prompt("u1", None, "Pick a name"),
        reply("a1", "u1", "Call it Azel."),
        prompt("u2", Some("a1"), "Shorter"),
        reply("a2", "u2", "Az."),
        prompt("u3", Some("a1"), "Why that name?"),
        reply("a3", "u3", "It is short."),
        reply("a4", "u3", "It is easy to say."),
    ];

    assert_eq!(
        shown(&session_history(&records)),
        vec![
            vec!["user: Pick a name", "reply: Call it Azel."],
            vec!["user: Why that name?", "reply: It is easy to say."],
        ]
    );
}

#[test]
fn each_turn_names_the_reply_a_copy_without_it_ends_at() {
    let records = [
        // A session that was continued opens with a reply.
        json!({"type": "assistant", "uuid": "a0", "message": {"content": [{"type": "text", "text": "Zero."}]}}),
        prompt("u1", Some("a0"), "First"),
        reply("a1", "u1", "One."),
        json!({"type": "assistant", "uuid": "side", "parentUuid": "a1", "isSidechain": true,
               "message": {"content": [{"type": "text", "text": "inside"}]}}),
        prompt("u2", Some("a1"), "Second"),
        reply("a2", "u2", "Two."),
        // The user went back to the first reply and asked something else.
        prompt("u3", Some("a1"), "Second, reworded"),
        reply("a3", "u3", "Again."),
        prompt("u4", Some("a3"), "Third"),
    ];
    let history = session_history(&records);
    let turns: Vec<&str> = history.turns.iter().map(|turn| turn.id.as_str()).collect();
    let reply = |uuid: &str| Some(uuid.to_string());

    assert_eq!(
        (turns, history.replies_before),
        (
            vec!["turn-0", "u1", "u3", "u4"],
            vec![None, reply("a0"), reply("a1"), reply("a3")]
        )
    );
}

#[test]
fn parallel_tool_calls_keep_every_call_and_result() {
    // One reply with two calls is stored as sibling records that share a
    // message ID, and each result hangs from its own call.
    let call = |uuid: &str, parent: &str, tool: &str, command: &str| {
        json!({"type": "assistant", "uuid": uuid, "parentUuid": parent,
               "message": {"id": "msg_1", "content": [
                   {"type": "tool_use", "id": tool, "name": "Bash", "input": {"command": command}}]}})
    };
    let result = |uuid: &str, parent: &str, tool: &str, output: &str| {
        json!({"type": "user", "uuid": uuid, "parentUuid": parent,
               "message": {"content": [{"type": "tool_result", "tool_use_id": tool, "content": output}]}})
    };
    let records = [
        prompt("u1", None, "Check both"),
        call("a1", "u1", "toolu_1", "ls"),
        call("a2", "a1", "toolu_2", "pwd"),
        result("r1", "a1", "toolu_1", "a.rs"),
        result("r2", "a2", "toolu_2", "/work"),
        reply("a3", "r2", "Both ran."),
    ];

    assert_eq!(
        shown(&session_history(&records)),
        vec![vec![
            "user: Check both",
            "command: ls -> a.rs",
            "command: pwd -> /work",
            "reply: Both ran.",
        ]]
    );
}

#[test]
fn records_without_parent_links_are_read_in_file_order() {
    let unlinked = [
        json!({"type": "user", "uuid": "u1", "message": {"content": "First"}}),
        json!({"type": "assistant", "uuid": "a1",
               "message": {"content": [{"type": "text", "text": "One."}]}}),
        json!({"type": "user", "message": {"content": "Second"}}),
        json!({"type": "assistant", "message": {"content": [{"type": "text", "text": "Two."}]}}),
    ];
    // The record `u2` continues from was lost, and a local command was
    // recorded on its own.
    let broken = [
        prompt("u1", None, "First"),
        reply("a1", "u1", "One."),
        prompt("u2", Some("gone"), "Second"),
        reply("a2", "u2", "Two."),
        json!({"type": "system", "uuid": "s1", "parentUuid": null, "subtype": "informational"}),
        prompt("u3", Some("s1"), "<command-name>/model</command-name>"),
    ];

    assert_eq!(
        (
            shown(&session_history(&unlinked)),
            shown(&session_history(&broken))
        ),
        (
            vec![
                vec!["user: First".to_string(), "reply: One.".to_string()],
                vec!["user: Second".to_string(), "reply: Two.".to_string()],
            ],
            vec![
                vec!["user: First".to_string(), "reply: One.".to_string()],
                vec!["user: Second".to_string(), "reply: Two.".to_string()],
                vec!["user: /model".to_string()],
            ],
        )
    );
}

#[test]
fn a_rewound_chat_uses_the_model_from_its_selected_branch() {
    let mut kept = reply("a1", "u1", "First");
    kept["message"]["model"] = json!("model-one");
    let mut later = reply("a2", "u2", "Second");
    later["message"]["model"] = json!("model-two");
    let records = [
        prompt("u1", None, "First"),
        kept,
        prompt("u2", Some("a1"), "Second"),
        later,
        json!({"type": "last-prompt", "leafUuid": "a1", "explicit": true}),
    ];
    assert_eq!(
        session_history(&records).model.as_deref(),
        Some("model-one")
    );
}

#[test]
fn a_rewind_holds_until_the_conversation_continues_from_it() {
    let rewound = |leaf: Value| json!({"type": "last-prompt", "leafUuid": leaf, "explicit": true});
    let mut records = vec![
        prompt("u1", None, "First"),
        reply("a1", "u1", "One."),
        prompt("u2", Some("a1"), "Second"),
        reply("a2", "u2", "Two."),
        // Claude Code notes the newest record after each turn.
        json!({"type": "last-prompt", "leafUuid": "a2"}),
        rewound(json!("a1")),
        // A late record of the turn the user rewound past.
        json!({"type": "system", "uuid": "s1", "parentUuid": "a2", "subtype": "turn_duration"}),
    ];
    let after_rewind = shown(&session_history(&records));

    records.push(prompt("u3", Some("a1"), "Third"));
    let continued = shown(&session_history(&records));

    records.push(rewound(Value::Null));
    let emptied = shown(&session_history(&records));

    records.push(prompt("u4", None, "Start over"));
    let restarted = shown(&session_history(&records));

    assert_eq!(
        (after_rewind, continued, emptied, restarted),
        (
            vec![vec!["user: First".to_string(), "reply: One.".to_string()]],
            vec![
                vec!["user: First".to_string(), "reply: One.".to_string()],
                vec!["user: Third".to_string()],
            ],
            Vec::new(),
            vec![vec!["user: Start over".to_string()]],
        )
    );
}

#[test]
fn a_compacted_conversation_keeps_what_came_before_it() {
    let records = [
        prompt("u1", None, "First"),
        reply("a1", "u1", "One."),
        reply("a0", "u1", "A reply the user had regenerated."),
        json!({"type": "progress", "uuid": "p1", "parentUuid": "a1"}),
        json!({"type": "system", "uuid": "c1", "parentUuid": null, "logicalParentUuid": "p1",
               "subtype": "compact_boundary"}),
        json!({"type": "attachment", "uuid": "t1", "parentUuid": "c1"}),
        // The summary Claude Code continues from is not something the user typed.
        json!({"type": "user", "uuid": "s1", "parentUuid": "t1", "isCompactSummary": true,
               "isVisibleInTranscriptOnly": true, "message": {"role": "user",
               "content": "This session is being continued from a previous conversation."}}),
        reply("a2", "s1", "Continuing."),
    ];

    assert_eq!(
        shown(&session_history(&records)),
        vec![vec![
            "user: First",
            "reply: One.",
            "compacted",
            "reply: Continuing."
        ]]
    );
}

#[test]
fn appended_records_extend_the_turns_until_the_user_rewinds() {
    let first = [prompt("u1", None, "First"), reply("a1", "u1", "One.")];
    let second = [prompt("u2", Some("a1"), "Second")];
    let rewind = [prompt("u3", Some("a1"), "Second, reworded")];
    let whole: Vec<Value> = first.iter().chain(&second).cloned().collect();

    let reader = HistoryReader::new(session(), cwd())
        .extend(&first)
        .and_then(|reader| reader.extend(&second))
        .expect("appended records extend the conversation");

    assert_eq!(reader.history(Tail::Settled), session_history(&whole));
    assert!(reader.extend(&rewind).is_none());
}

/// How each turn ended, and the error it ended with.
fn outcomes(history: &History) -> Vec<(TurnStatus, Option<String>)> {
    history
        .turns
        .iter()
        .map(|turn| {
            let error = turn.error.as_ref().map(|error| error.message.clone());
            (turn.status.clone(), error)
        })
        .collect()
}

#[test]
fn reopened_turns_keep_how_they_ended() {
    let records = [
        prompt("u1", None, "Explain the build"),
        reply("a1", "u1", "It starts with"),
        json!({"type": "user", "uuid": "i1", "parentUuid": "a1", "rowSource": "harness",
               "message": {"role": "user", "content": [
                   {"type": "text", "text": "[Request interrupted by user]"}]}}),
        // A part of the stopped reply that was saved after the marker.
        reply("a2", "i1", "the manifest."),
        prompt("u2", Some("a2"), "Run the tests"),
        json!({"type": "assistant", "uuid": "a3", "parentUuid": "u2", "isApiErrorMessage": true,
               "error": "rate_limit",
               "message": {"model": "<synthetic>", "content": [
                   {"type": "text", "text": "API Error: 429 rate limited"}]}}),
        prompt("u3", Some("a3"), "Run them now"),
        json!({"type": "assistant", "uuid": "a4", "parentUuid": "u3", "message": {"content": [
            {"type": "tool_use", "id": "toolu_1", "name": "Bash", "input": {"command": "cargo test"}}]}}),
        json!({"type": "user", "uuid": "i2", "parentUuid": "a4", "message": {"content": [
            {"type": "text", "text": "[Request interrupted by user for tool use]"}]}}),
        prompt("u4", Some("i2"), "Thanks"),
        reply("a5", "u4", "You are welcome."),
    ];
    let history = session_history(&records);

    assert_eq!(
        (outcomes(&history), shown(&history)),
        (
            vec![
                (TurnStatus::Interrupted, None),
                (
                    TurnStatus::Failed,
                    Some("API Error: 429 rate limited".to_string())
                ),
                (TurnStatus::Interrupted, None),
                (TurnStatus::Completed, None),
            ],
            vec![
                vec![
                    "user: Explain the build".to_string(),
                    "reply: It starts with".to_string(),
                    "reply: the manifest.".to_string(),
                ],
                vec!["user: Run the tests".to_string()],
                vec![
                    "user: Run them now".to_string(),
                    "command: cargo test -> Interrupted".to_string(),
                ],
                vec![
                    "user: Thanks".to_string(),
                    "reply: You are welcome.".to_string()
                ],
            ],
        )
    );
}

#[test]
fn an_image_only_prompt_starts_its_own_turn_when_reopened() {
    let image = json!({"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": "AAAA"}});
    let records = [
        prompt("u1", None, "Name the color."),
        reply("a1", "u1", "Ready"),
        json!({"type": "user", "uuid": "u2", "parentUuid": "a1", "message": {"content": [image, image]}}),
        reply("a2", "u2", "Red and red"),
    ];
    let history = session_history(&records);
    let input = UserInput::Image {
        image: codex_app_server_protocol::ImageReference::Inline {
            url: "data:image/png;base64,AAAA".into(),
        },
        detail: None,
    };
    assert_eq!(history.turns.len(), 2);
    assert_eq!(
        payloads(&history.turns[1]),
        vec![
            ThreadItemPayload::UserMessage {
                id: "u2".into(),
                client_id: None,
                content: vec![input.clone(), input]
            },
            agent_message("a2:0".into(), "Red and red".into()),
        ]
    );
}

#[test]
fn quoting_an_interrupt_marker_preserves_the_users_turn() {
    let content = json!([
        {"type":"text","text":"[Request interrupted by user]"},
        {"type":"text","text":"Please explain this message"}
    ]);
    assert!(!prompt::is_interruption(&content));
    assert_eq!(
        prompt::inputs(&content),
        vec![UserInput::Text {
            text: "Please explain this message".into(),
            text_elements: vec![]
        }]
    );
}

#[test]
fn a_turn_the_session_is_still_running_is_in_progress() {
    let records = [
        prompt("u1", None, "First"),
        json!({"type": "assistant", "uuid": "a1", "parentUuid": "u1", "message": {"content": [
            {"type": "tool_use", "id": "toolu_1", "name": "Bash", "input": {"command": "sleep 1"}}]}}),
        prompt("u2", Some("a1"), "Second"),
        json!({"type": "assistant", "uuid": "a2", "parentUuid": "u2", "message": {"content": [
            {"type": "tool_use", "id": "toolu_2", "name": "Bash", "input": {"command": "sleep 2"}}]}}),
    ];
    let reader = HistoryReader::new(session(), cwd())
        .extend(&records)
        .expect("a new reader takes any records");
    let statuses = |tail: Tail<'_>| -> Vec<_> {
        let history = reader.history(tail);
        let commands = history
            .turns
            .iter()
            .map(|turn| match &turn.items[1].payload {
                ThreadItemPayload::CommandExecution { status, .. } => status.clone(),
                other => panic!("expected a command, got {other:?}"),
            });
        history
            .turns
            .iter()
            .map(|turn| turn.status.clone())
            .zip(commands)
            .collect()
    };
    let cut_short = (
        TurnStatus::Interrupted,
        codex_app_server_protocol::CommandExecutionStatus::Failed,
    );
    let running = codex_app_server_protocol::CommandExecutionStatus::InProgress;

    assert_eq!(
        (
            statuses(Tail::Settled),
            statuses(Tail::Running("u2")),
            // A turn Azel did not start, such as one a finished background
            // task set off, extends the last prompt's turn.
            statuses(Tail::Running("another turn")),
        ),
        (
            vec![cut_short.clone(), cut_short.clone()],
            vec![cut_short.clone(), (TurnStatus::InProgress, running.clone())],
            vec![cut_short, (TurnStatus::Completed, running)],
        )
    );
}
