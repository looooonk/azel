//! An in-memory ACP agent that behaves like `agy acp` 1.5.26 where Azel
//! depends on it: settings that reset on reopening, replays on load, tool
//! permission requests, cancellation, quota errors, and crashes.
//!
//! A prompt's text picks its script: `edit` asks to edit a file, `command`
//! asks to run one, `wait` runs until cancelled, `slow` replies after a
//! moment, `quota` fails for quota, `crash` exits the process, and anything
//! else gets a short reply.

#![allow(clippy::expect_used, clippy::unwrap_used)]

use super::AntigravityHost;
use super::Launcher;
use crate::HostEvent;
use crate::store::Store;
use azel_antigravity::AcpClient;
use azel_antigravity::ToolPermissions;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ServerRequest;
use serde_json::Value;
use serde_json::json;
use std::collections::BTreeMap;
use std::collections::HashMap;
use std::sync::Arc;
use std::sync::Mutex;
use std::time::Duration;
use tokio::io::AsyncBufReadExt;
use tokio::io::AsyncWriteExt;
use tokio::io::BufReader;
use tokio::sync::Notify;
use tokio::sync::Semaphore;
use tokio::sync::mpsc;
use tokio::sync::oneshot;

pub(crate) const PROJECT: &str = "/workspace/project";
pub(crate) const OTHER_PROJECT: &str = "/workspace/other";

/// What the fake agent saw and holds, shared by every process it starts.
#[derive(Default)]
pub(crate) struct Agent {
    pub(crate) sessions: BTreeMap<String, FakeSession>,
    /// Every request and notification Azel sent, as `method` and params.
    pub(crate) received: Vec<(String, Value)>,
    pub(crate) processes: usize,
    next_session: u64,
    /// What `agy usage --json` prints; `None` fails the read.
    pub(crate) quota: Option<String>,
    /// The model new and reopened sessions start on, in place of Gemini 4
    /// Neon, as when another model was picked in `agy` itself.
    pub(crate) default_model: Option<String>,
    pub(crate) quota_reads: usize,
    /// When set, `session/load` replays one update for each permit, and the
    /// rest once this is closed.
    pub(crate) replay: Option<Arc<Semaphore>>,
}

#[derive(Clone, Default)]
pub(crate) struct FakeSession {
    pub(crate) cwd: String,
    pub(crate) model: String,
    pub(crate) level: String,
    pub(crate) mode: String,
    /// The updates `session/load` replays.
    pub(crate) transcript: Vec<Value>,
    pub(crate) title: Option<String>,
}

impl Agent {
    /// The `session/set_config_option` changes Azel made, in order.
    pub(crate) fn config_changes(&self) -> Vec<(String, String)> {
        self.received
            .iter()
            .filter(|(method, _)| method == "session/set_config_option")
            .map(|(_, params)| {
                (
                    params["configId"].as_str().unwrap().to_string(),
                    params["value"].as_str().unwrap().to_string(),
                )
            })
            .collect()
    }

    pub(crate) fn methods(&self) -> Vec<&str> {
        self.received
            .iter()
            .map(|(method, _)| method.as_str())
            .collect()
    }
}

/// A host whose processes are fake agents sharing `agent`.
pub(crate) fn fake_host(
    store: Store,
    agent: Arc<Mutex<Agent>>,
) -> (AntigravityHost, mpsc::UnboundedReceiver<HostEvent>) {
    let reader = agent.clone();
    let quota: super::ReadQuota = Arc::new(move || {
        let mut agent = reader.lock().unwrap();
        agent.quota_reads += 1;
        let output = agent
            .quota
            .clone()
            .ok_or_else(|| azel_antigravity::AntigravityError::Quota("signed out".to_string()))?;
        azel_antigravity::QuotaReport::parse(&output)
    });
    let connect: super::Connect = Arc::new(move |_cwd, permissions, handler| {
        let agent = agent.clone();
        Box::pin(async move {
            let (client_end, agent_end) = tokio::io::duplex(1 << 20);
            let (client_read, client_write) = tokio::io::split(client_end);
            agent.lock().unwrap().processes += 1;
            tokio::spawn(run(agent_end, agent, permissions));
            AcpClient::connect(client_read, client_write, handler).await
        })
    });
    AntigravityHost::with_launcher(store, Launcher::Test { connect, quota })
}

/// Receives the next event, failing the test if none comes in time.
pub(crate) async fn next_event(events: &mut mpsc::UnboundedReceiver<HostEvent>) -> HostEvent {
    tokio::time::timeout(Duration::from_secs(5), events.recv())
        .await
        .expect("timed out waiting for an event")
        .expect("the host stopped")
}

/// Receives events until `done` matches one, returning them all.
pub(crate) async fn events_until(
    events: &mut mpsc::UnboundedReceiver<HostEvent>,
    done: impl Fn(&HostEvent) -> bool,
) -> Vec<HostEvent> {
    let mut seen = Vec::new();
    loop {
        let event = next_event(events).await;
        let finished = done(&event);
        seen.push(event);
        if finished {
            return seen;
        }
    }
}

pub(crate) fn is_turn_completed(event: &HostEvent) -> bool {
    matches!(event, HostEvent::Notification(n) if matches!(**n, ServerNotification::TurnCompleted(_)))
}

pub(crate) fn is_request(event: &HostEvent) -> bool {
    matches!(event, HostEvent::Request(_))
}

pub(crate) fn request_of(event: &HostEvent) -> ServerRequest {
    match event {
        HostEvent::Request(request) => (**request).clone(),
        HostEvent::Notification(notification) => panic!("expected a request, got {notification:?}"),
    }
}

/// The method name of each notification, for comparing event sequences.
pub(crate) fn kinds(events: &[HostEvent]) -> Vec<String> {
    events
        .iter()
        .map(|event| match event {
            HostEvent::Request(request) => {
                let value = serde_json::to_value(request).unwrap();
                value["method"].as_str().unwrap_or_default().to_string()
            }
            HostEvent::Notification(notification) => {
                let value = serde_json::to_value(notification).unwrap();
                value["method"].as_str().unwrap_or_default().to_string()
            }
        })
        .collect()
}

type Outgoing = mpsc::UnboundedSender<Option<Value>>;

#[derive(Clone)]
struct Process {
    permissions: ToolPermissions,
    agent: Arc<Mutex<Agent>>,
    out: Outgoing,
    answers: Arc<Mutex<HashMap<String, oneshot::Sender<Value>>>>,
    cancels: Arc<Mutex<HashMap<String, Arc<Notify>>>>,
    next_request: Arc<Mutex<u64>>,
}

async fn run(
    stream: tokio::io::DuplexStream,
    agent: Arc<Mutex<Agent>>,
    permissions: ToolPermissions,
) {
    let (read, mut write) = tokio::io::split(stream);
    let (out, mut outgoing) = mpsc::unbounded_channel::<Option<Value>>();
    tokio::spawn(async move {
        // `None` ends the process, closing its output.
        while let Some(Some(message)) = outgoing.recv().await {
            let mut line = message.to_string();
            line.push('\n');
            if write.write_all(line.as_bytes()).await.is_err() {
                return;
            }
        }
        let _ = write.shutdown().await;
    });
    let process = Process {
        permissions,
        agent,
        out,
        answers: Arc::default(),
        cancels: Arc::default(),
        next_request: Arc::default(),
    };
    let mut lines = BufReader::new(read).lines();
    while let Ok(Some(line)) = lines.next_line().await {
        let message: Value = serde_json::from_str(&line).unwrap();
        let method = message["method"].as_str().map(str::to_string);
        let params = message.get("params").cloned().unwrap_or(Value::Null);
        match (method, message.get("id").cloned()) {
            (Some(method), id) => {
                process
                    .agent
                    .lock()
                    .unwrap()
                    .received
                    .push((method.clone(), params.clone()));
                match id {
                    Some(id) => process.request(&method, id, params).await,
                    None if method == "session/cancel" => {
                        let session = params["sessionId"].as_str().unwrap_or_default();
                        if let Some(cancel) = process.cancels.lock().unwrap().get(session) {
                            cancel.notify_one();
                        }
                    }
                    None => {}
                }
            }
            (None, Some(id)) => {
                let answer = process.answers.lock().unwrap().remove(&id.to_string());
                if let Some(answer) = answer {
                    let _ = answer.send(message["result"].clone());
                }
            }
            (None, None) => {}
        }
    }
}

impl Process {
    fn send(&self, message: Value) {
        let _ = self.out.send(Some(message));
    }

    fn reply(&self, id: &Value, result: Value) {
        self.send(json!({"jsonrpc": "2.0", "id": id, "result": result}));
    }

    fn fail(&self, id: &Value, code: i64, message: &str) {
        self.send(json!({"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message}}));
    }

    fn update(&self, session: &str, update: Value) {
        self.send(json!({"jsonrpc": "2.0", "method": "session/update",
                         "params": {"sessionId": session, "update": update}}));
    }

    async fn request(&self, method: &str, id: Value, params: Value) {
        let session = params["sessionId"].as_str().unwrap_or_default().to_string();
        match method {
            "initialize" => self.reply(
                &id,
                json!({"protocolVersion": 1, "agentCapabilities": {"loadSession": true,
                    "sessionCapabilities": {"list": {}, "resume": {}, "close": {}}},
                    "agentInfo": {"name": "Fake ACP Server", "version": "test"}}),
            ),
            "session/new" => {
                let id_value = {
                    let mut agent = self.agent.lock().unwrap();
                    agent.next_session += 1;
                    let session = format!("00000000-0000-4000-8000-{:012}", agent.next_session);
                    let defaults = FakeSession::defaults_of(&agent);
                    agent.sessions.insert(
                        session.clone(),
                        FakeSession {
                            cwd: params["cwd"].as_str().unwrap().to_string(),
                            ..defaults
                        },
                    );
                    session
                };
                let options = self.options(&id_value);
                self.reply(
                    &id,
                    json!({"sessionId": id_value, "configOptions": options,
                    "models": models()}),
                );
                self.update(
                    &id_value,
                    json!({"sessionUpdate": "available_commands_update",
                    "availableCommands": [{"name": "goal", "description": "Set a goal"},
                        {"name": "compact", "description": "Compact the conversation"}]}),
                );
            }
            "session/load" | "session/resume" => {
                let found = {
                    let mut agent = self.agent.lock().unwrap();
                    let defaults = FakeSession::defaults_of(&agent);
                    agent.sessions.get_mut(&session).map(|fake| {
                        // Reopening resets a session's settings, as agy does.
                        let transcript = fake.transcript.clone();
                        let FakeSession {
                            model, level, mode, ..
                        } = defaults;
                        (fake.model, fake.level, fake.mode) = (model, level, mode);
                        transcript
                    })
                };
                let Some(transcript) = found else {
                    self.fail(&id, -32002, "Session not found");
                    return;
                };
                if method == "session/load" {
                    let replay = self.agent.lock().unwrap().replay.clone();
                    for update in transcript {
                        if let Some(replay) = &replay
                            && let Ok(permit) = replay.acquire().await
                        {
                            permit.forget();
                        }
                        self.update(&session, update);
                    }
                }
                self.reply(&id, json!({"configOptions": self.options(&session)}));
            }
            "session/set_config_option" => {
                let value = params["value"].as_str().unwrap_or_default().to_string();
                let error = {
                    let mut agent = self.agent.lock().unwrap();
                    let fake = agent.sessions.get_mut(&session).unwrap();
                    match params["configId"].as_str() {
                        Some("model") if !MODELS.contains(&value.as_str()) => {
                            Some("Unknown model ID".to_string())
                        }
                        Some("model") => {
                            fake.model = value;
                            None
                        }
                        Some("thought_level")
                            if fake.model == "gemini-4-carbon" && value == "xhigh" =>
                        {
                            Some(format!(
                                "Thinking level \"{value}\" is not offered for model {}",
                                fake.model
                            ))
                        }
                        Some("thought_level") => {
                            fake.level = value;
                            None
                        }
                        Some(_) => {
                            fake.mode = value;
                            None
                        }
                        None => Some("missing configId".to_string()),
                    }
                };
                match error {
                    Some(message) => self.fail(&id, -32602, &message),
                    None => self.reply(&id, json!({"configOptions": self.options(&session)})),
                }
            }
            "session/list" => {
                let sessions: Vec<Value> = self
                    .agent
                    .lock()
                    .unwrap()
                    .sessions
                    .iter()
                    .filter(|(_, fake)| !fake.transcript.is_empty())
                    .map(|(id, fake)| {
                        json!({"sessionId": id, "cwd": fake.cwd, "title": fake.title,
                        "updatedAt": "2026-12-01T10:00:00Z"})
                    })
                    .collect();
                self.reply(&id, json!({"sessions": sessions}));
            }
            "session/close" => self.reply(&id, json!({})),
            "session/prompt" => {
                // Registered before the next message is read, so a cancel
                // right after the prompt finds it.
                let cancel = Arc::new(Notify::new());
                self.cancels
                    .lock()
                    .unwrap()
                    .insert(session.clone(), cancel.clone());
                let process = self.clone();
                tokio::spawn(async move { process.prompt(id, session, params, cancel).await });
            }
            _ => self.fail(&id, -32601, "Method not found"),
        }
    }

    async fn prompt(&self, id: Value, session: String, params: Value, cancel: Arc<Notify>) {
        let text = params["prompt"][0]["text"]
            .as_str()
            .unwrap_or_default()
            .to_string();
        let record = |update: Value| {
            let mut agent = self.agent.lock().unwrap();
            let fake = agent.sessions.get_mut(&session).unwrap();
            fake.title.get_or_insert_with(|| text.clone());
            fake.transcript.push(update);
        };
        record(
            json!({"sessionUpdate": "user_message_chunk", "content": {"type": "text", "text": text}}),
        );
        if text.contains("crash") {
            let _ = self.out.send(None);
            return;
        }
        if text.contains("quota") {
            self.fail(
                &id,
                -32603,
                "RESOURCE_EXHAUSTED: You have exhausted your quota",
            );
            return;
        }
        if text.contains("wait") {
            self.update(
                &session,
                json!({"sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": "working"}}),
            );
            cancel.notified().await;
            self.reply(&id, json!({"stopReason": "cancelled"}));
            return;
        }
        if text.contains("slow") {
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
        if text.contains("edit") || text.contains("command") {
            let call = if text.contains("edit") {
                json!({"toolCallId": "call_edit", "kind": "edit", "title": "File fixture.txt",
                    "name": "edit_file", "status": "pending",
                    "locations": [{"path": format!("{PROJECT}/fixture.txt")}],
                    "content": [{"type": "diff", "path": format!("{PROJECT}/fixture.txt"),
                                 "oldText": "hello fixture\n", "newText": "hello azel\n"}]})
            } else {
                json!({"toolCallId": "call_command", "kind": "execute", "title": "rm fixture.txt",
                    "name": "run_command", "status": "pending",
                    "rawInput": {"CommandLine": "rm fixture.txt"}})
            };
            let mut announced = call.clone();
            announced["sessionUpdate"] = json!("tool_call");
            if let Some(fields) = announced.as_object_mut() {
                fields.remove("content");
            }
            self.update(&session, announced);
            let answer = match self.permissions {
                ToolPermissions::Configured => self.ask(&session, call.clone()).await,
                ToolPermissions::FullAccess => json!({"outcome": {"optionId": "allow"}}),
            };
            let call_id = call["toolCallId"].clone();
            let finished = match answer["outcome"]["optionId"].as_str() {
                Some("allow") => json!({"sessionUpdate": "tool_call_update", "toolCallId": call_id,
                    "status": "completed", "content": call["content"].clone()}),
                Some(_) => json!({"sessionUpdate": "tool_call_update", "toolCallId": call_id,
                    "status": "failed", "rawOutput": "user denied permission"}),
                None => {
                    // Cancelled while asking.
                    self.reply(&id, json!({"stopReason": "cancelled"}));
                    return;
                }
            };
            self.update(&session, finished.clone());
            let mut stored = call;
            stored["sessionUpdate"] = json!("tool_call");
            stored["status"] = finished["status"].clone();
            record(stored);
        }
        self.update(
            &session,
            json!({"sessionUpdate": "agent_thought_chunk",
            "content": {"type": "text", "text": "Thinking"}}),
        );
        let reply = format!("Done: {text}");
        for chunk in [&reply[..5], &reply[5..]] {
            self.update(
                &session,
                json!({"sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": chunk}}),
            );
        }
        record(
            json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": reply}}),
        );
        self.update(
            &session,
            json!({"sessionUpdate": "usage_update", "used": 1200, "size": 1_048_576}),
        );
        self.reply(
            &id,
            json!({"stopReason": "end_turn", "usage": {"inputTokens": 1000,
            "outputTokens": 200, "thoughtTokens": 50, "cachedReadTokens": 0, "totalTokens": 1200}}),
        );
    }

    /// Asks Azel for permission and waits for its answer.
    async fn ask(&self, session: &str, call: Value) -> Value {
        let request_id = {
            let mut next = self.next_request.lock().unwrap();
            *next += 1;
            next.to_string()
        };
        let (answer, answered) = oneshot::channel();
        self.answers
            .lock()
            .unwrap()
            .insert(format!("\"{request_id}\""), answer);
        self.send(
            json!({"jsonrpc": "2.0", "id": request_id, "method": "session/request_permission",
            "params": {"sessionId": session, "toolCall": call, "options": [
                {"optionId": "allow", "name": "Allow", "kind": "allow_once"},
                {"optionId": "deny", "name": "Deny", "kind": "reject_once"}]}}),
        );
        answered.await.unwrap_or(Value::Null)
    }

    fn options(&self, session: &str) -> Value {
        let fake = self.agent.lock().unwrap().sessions[session].clone();
        let choices = |values: &[&str]| -> Vec<Value> {
            values
                .iter()
                .map(|value| json!({"value": value, "name": value}))
                .collect()
        };
        json!([
            {"id": "model", "name": "Model", "type": "select", "currentValue": fake.model,
             "options": choices(&MODELS)},
            {"id": "thought_level", "name": "Thinking Level", "type": "select",
             "currentValue": fake.level, "options": choices(&["low", "medium", "high", "xhigh"])},
            {"id": "mode", "name": "Mode", "type": "select", "currentValue": fake.mode,
             "options": choices(&["default", "accept-edits", "auto", "plan"])},
        ])
    }
}

/// The models agy offers, Gemini ones and a model Azel does not offer.
const MODELS: [&str; 4] = [
    "gemini-4-neon",
    "gemini-4-carbon",
    "gemini-4-hydrogen",
    "claude-opus-5-5",
];

fn models() -> Value {
    let ids: Vec<Value> = [
        "gemini-4-neon-low",
        "gemini-4-neon-medium",
        "gemini-4-neon-high",
        "gemini-4-neon-xhigh",
        "gemini-4-carbon-low",
        "gemini-4-carbon-medium",
        "gemini-4-carbon-high",
        "gemini-4-hydrogen-low",
        "gemini-4-hydrogen-medium",
        "gemini-4-hydrogen-high",
        "gemini-4-hydrogen-xhigh",
    ]
    .iter()
    .map(|id| json!({"modelId": id, "name": id}))
    .collect();
    json!({"currentModelId": "gemini-4-neon-high", "availableModels": ids})
}

impl FakeSession {
    /// The settings a session starts or reopens with.
    fn defaults_of(agent: &Agent) -> Self {
        Self {
            model: agent
                .default_model
                .clone()
                .unwrap_or_else(|| "gemini-4-neon".to_string()),
            level: "high".to_string(),
            mode: "default".to_string(),
            ..Self::default()
        }
    }
}
