use super::super::test_support::Agent;
use super::super::test_support::OTHER_PROJECT;
use super::super::test_support::PROJECT;
use super::super::test_support::events_until;
use super::super::test_support::fake_host;
use super::super::test_support::is_turn_completed;
use super::*;
use crate::store::Store;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ThreadItemPayload;
use codex_app_server_protocol::UserInput;
use pretty_assertions::assert_eq;
use std::sync::Arc;
use std::sync::Mutex;

fn project() -> AbsolutePathBuf {
    AbsolutePathBuf::from_absolute_path(PROJECT).unwrap()
}

fn hydrogen_medium() -> AntigravitySettings {
    AntigravitySettings {
        model: Some("gemini-4-hydrogen".to_string()),
        thought_level: Some("medium".to_string()),
        mode: None,
    }
}

fn text(text: &str) -> Vec<UserInput> {
    vec![UserInput::Text {
        text: text.to_string(),
        text_elements: Vec::new(),
    }]
}

#[tokio::test]
async fn starts_a_conversation_with_the_chosen_settings_confirmed_by_antigravity() {
    let agent = Arc::new(Mutex::new(Agent::default()));
    let (host, _events) = fake_host(Store::in_memory(), agent.clone());
    let opened = host
        .start_thread(project(), Vec::new(), hydrogen_medium())
        .await
        .unwrap();
    assert_eq!(opened.thread.model_provider, crate::ANTIGRAVITY_PROVIDER_ID);
    assert_eq!(opened.thread.model.as_deref(), Some("gemini-4-hydrogen"));
    assert_eq!(
        agent.lock().unwrap().config_changes(),
        [
            ("model".to_string(), "gemini-4-hydrogen".to_string()),
            ("thought_level".to_string(), "medium".to_string()),
        ]
    );
    assert_eq!(
        host.thread_settings(&opened.thread.id),
        Some(AntigravitySettings {
            mode: Some("default".to_string()),
            ..hydrogen_medium()
        })
    );
    assert!(host.owns(&opened.thread.id));
}

#[tokio::test]
async fn reopens_a_conversation_with_its_history_and_settings() {
    let agent = Arc::new(Mutex::new(Agent::default()));
    let dir = tempfile::tempdir().unwrap();
    let store_path = dir.path().join("antigravity-sessions.json");
    let id = {
        let (host, mut events) = fake_host(Store::load(store_path.clone()), agent.clone());
        let opened = host
            .start_thread(project(), Vec::new(), hydrogen_medium())
            .await
            .unwrap();
        let id = opened.thread.id;
        host.start_turn(
            &id,
            text("say hi"),
            "client-1".to_string(),
            AntigravitySettings::default(),
        )
        .await
        .unwrap();
        events_until(&mut events, is_turn_completed).await;
        id
    };
    agent.lock().unwrap().received.clear();

    // Another interface opens the same conversation in a new host.
    let (host, _events) = fake_host(Store::load(store_path), agent.clone());
    let reopened = host
        .resume_thread(
            &id,
            AbsolutePathBuf::from_absolute_path(OTHER_PROJECT).unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(reopened.thread.cwd.as_path(), project().as_path());
    assert_eq!(reopened.thread.model.as_deref(), Some("gemini-4-hydrogen"));
    let items: Vec<(String, String)> = reopened.turns[0]
        .items
        .iter()
        .map(|item| match &item.payload {
            ThreadItemPayload::UserMessage { id, content, .. } => {
                let UserInput::Text { text, .. } = &content[0] else {
                    panic!("expected text");
                };
                (id.clone(), text.clone())
            }
            ThreadItemPayload::AgentMessage { id, text, .. } => (id.clone(), text.clone()),
            other => panic!("unexpected item {other:?}"),
        })
        .collect();
    assert_eq!(
        items,
        [
            (format!("{id}:t0:user"), "say hi".to_string()),
            (format!("{id}:t0:i1"), "Done: say hi".to_string()),
        ]
    );
    let agent = agent.lock().unwrap();
    assert_eq!(
        agent.methods(),
        [
            // Listing finds the conversation's directory, whose process
            // then opens it.
            "initialize",
            "session/list",
            "initialize",
            "session/load",
            "session/set_config_option",
            "session/set_config_option",
        ]
    );
    assert_eq!(
        agent.config_changes(),
        [
            ("model".to_string(), "gemini-4-hydrogen".to_string()),
            ("thought_level".to_string(), "medium".to_string()),
        ]
    );
}

#[tokio::test]
async fn lists_conversations_by_directory_and_archive_state() {
    let agent = Arc::new(Mutex::new(Agent::default()));
    let (host, mut events) = fake_host(Store::in_memory(), agent.clone());
    let mut ids = Vec::new();
    for cwd in [PROJECT, OTHER_PROJECT] {
        let cwd = AbsolutePathBuf::from_absolute_path(cwd).unwrap();
        let opened = host
            .start_thread(cwd, Vec::new(), AntigravitySettings::default())
            .await
            .unwrap();
        host.start_turn(
            &opened.thread.id,
            text("hello"),
            "client".to_string(),
            AntigravitySettings::default(),
        )
        .await
        .unwrap();
        events_until(&mut events, is_turn_completed).await;
        ids.push(opened.thread.id);
    }
    // A conversation without a prompt is never saved, so it is not listed.
    host.start_thread(project(), Vec::new(), AntigravitySettings::default())
        .await
        .unwrap();
    host.set_archived(&ids[0], true).unwrap();
    let list = |filter: ListFilter| {
        let host = host.clone();
        async move {
            host.list_threads(&filter, &project())
                .await
                .unwrap()
                .into_iter()
                .map(|thread| thread.id)
                .collect::<Vec<_>>()
        }
    };
    assert_eq!(
        list(ListFilter {
            cwd: Some(AbsolutePathBuf::from_absolute_path(OTHER_PROJECT).unwrap()),
            ..ListFilter::default()
        })
        .await,
        [ids[1].clone()]
    );
    assert_eq!(list(ListFilter::default()).await, [ids[1].clone()]);
    assert_eq!(
        list(ListFilter {
            archived: true,
            ..ListFilter::default()
        })
        .await,
        [ids[0].clone()]
    );
    assert_eq!(
        list(ListFilter {
            search: Some("HELLO".to_string()),
            ..ListFilter::default()
        })
        .await,
        [ids[1].clone()]
    );
}

#[tokio::test]
async fn keeps_antigravitys_choice_when_it_rejects_a_setting() {
    let agent = Arc::new(Mutex::new(Agent::default()));
    let (host, mut events) = fake_host(Store::in_memory(), agent.clone());
    let opened = host
        .start_thread(project(), Vec::new(), AntigravitySettings::default())
        .await
        .unwrap();
    let accepted = host
        .update_settings(
            &opened.thread.id,
            AntigravitySettings {
                model: Some("gemini-9-imaginary".to_string()),
                ..AntigravitySettings::default()
            },
        )
        .await
        .unwrap();
    assert_eq!(accepted.model.as_deref(), Some("gemini-4-neon"));
    let warning = events_until(&mut events, |event| {
        matches!(event, crate::HostEvent::Notification(n) if matches!(**n, ServerNotification::Warning(_)))
    })
    .await;
    let crate::HostEvent::Notification(notification) = warning.last().unwrap() else {
        panic!("expected a warning");
    };
    let ServerNotification::Warning(warning) = &**notification else {
        panic!("expected a warning");
    };
    assert_eq!(
        warning.message,
        "Antigravity kept its own model setting: Unknown model ID"
    );
}

#[tokio::test]
async fn skips_a_thinking_level_the_model_does_not_offer() {
    let agent = Arc::new(Mutex::new(Agent::default()));
    let (host, _events) = fake_host(Store::in_memory(), agent.clone());
    host.warm_up(&project()).await.unwrap();
    agent.lock().unwrap().received.clear();
    host.start_thread(
        project(),
        Vec::new(),
        AntigravitySettings {
            model: Some("gemini-4-carbon".to_string()),
            thought_level: Some("xhigh".to_string()),
            mode: None,
        },
    )
    .await
    .unwrap();
    assert_eq!(
        agent.lock().unwrap().config_changes(),
        [("model".to_string(), "gemini-4-carbon".to_string())]
    );
}

#[tokio::test]
async fn says_when_antigravity_has_no_such_conversation() {
    let agent = Arc::new(Mutex::new(Agent::default()));
    let (host, _events) = fake_host(Store::in_memory(), agent);
    let error = host
        .resume_thread("00000000-0000-4000-8000-000000000099", project())
        .await
        .unwrap_err();
    assert_eq!(
        error.to_string(),
        "Antigravity has no conversation 00000000-0000-4000-8000-000000000099"
    );
    assert!(!host.owns("00000000-0000-4000-8000-000000000099"));
}

#[tokio::test]
async fn conversations_run_only_gemini_models() {
    let agent = Arc::new(Mutex::new(Agent::default()));
    agent.lock().unwrap().default_model = Some("claude-opus-5-5".to_string());
    let dir = tempfile::tempdir().unwrap();
    let store_path = dir.path().join("antigravity-sessions.json");
    let model_of = |id: &str| agent.lock().unwrap().sessions[id].model.clone();
    let id = {
        let (host, _events) = fake_host(Store::load(store_path.clone()), agent.clone());

        // Antigravity's own default is a Claude model; a new conversation
        // moves to the first Gemini model, and the picker offers no other.
        let id = host
            .start_thread(project(), Vec::new(), AntigravitySettings::default())
            .await
            .unwrap()
            .thread
            .id;
        assert_eq!(model_of(&id), "gemini-4-neon");
        let catalog = host.cached_catalog().unwrap();
        let offered: Vec<&str> = catalog
            .models
            .iter()
            .map(|model| model.id.as_str())
            .collect();
        assert_eq!(
            offered,
            ["gemini-4-neon", "gemini-4-carbon", "gemini-4-hydrogen"]
        );
        assert_eq!(catalog.default_model.as_deref(), Some("gemini-4-neon"));

        // A Claude choice is ignored; a Gemini choice applies.
        let claude = AntigravitySettings {
            model: Some("claude-opus-5-5".to_string()),
            ..AntigravitySettings::default()
        };
        let kept = host.update_settings(&id, claude).await.unwrap();
        assert_eq!(kept.model.as_deref(), Some("gemini-4-neon"));
        let chosen = host.update_settings(&id, hydrogen_medium()).await.unwrap();
        assert_eq!(chosen.model.as_deref(), Some("gemini-4-hydrogen"));
        id
    };

    // Reopening resets the conversation to Antigravity's Claude default;
    // Azel puts back the saved Gemini choice.
    let (host, _events) = fake_host(Store::load(store_path), agent.clone());
    host.resume_thread(&id, project()).await.unwrap();
    assert_eq!(model_of(&id), "gemini-4-hydrogen");
    assert_eq!(
        host.thread_settings(&id)
            .and_then(|settings| settings.model),
        Some("gemini-4-hydrogen".to_string())
    );
    assert!(
        !agent
            .lock()
            .unwrap()
            .config_changes()
            .iter()
            .any(|(option, value)| option == "model" && value == "claude-opus-5-5"),
        "Azel never selects a Claude model"
    );
}
