use super::*;
use pretty_assertions::assert_eq;
use serde_json::json;

fn cwd() -> AbsolutePathBuf {
    AbsolutePathBuf::try_from(std::path::PathBuf::from("/work")).expect("absolute path")
}

fn session_history(records: &[Value]) -> History {
    let agents = AgentThreads::new("7f48aad0-b99f-409d-acf8-023c80ad56c4", HashMap::new());
    turns_from_transcript(records, &cwd(), Transcript::Session(&agents))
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
