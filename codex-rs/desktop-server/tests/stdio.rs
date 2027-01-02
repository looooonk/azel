use codex_utils_cargo_bin::cargo_bin;
use pretty_assertions::assert_eq;
use serde_json::Value;
use serde_json::json;
use std::io::BufRead;
use std::io::BufReader;
use std::io::Write;
use std::path::Path;
use std::process::Child;
use std::process::ChildStdin;
use std::process::ChildStdout;
use std::process::Command;
use std::process::Stdio;

fn call(
    input: &mut ChildStdin,
    output: &mut BufReader<ChildStdout>,
    method: &str,
    params: Value,
) -> anyhow::Result<Value> {
    writeln!(
        input,
        "{}",
        json!({"id": 5, "method": method, "params": params})
    )?;
    let mut line = String::new();
    output.read_line(&mut line)?;
    Ok(serde_json::from_str(&line)?)
}

fn server(path: &Path) -> anyhow::Result<Child> {
    server_for(path, &[])
}

fn server_for(path: &Path, args: &[&str]) -> anyhow::Result<Child> {
    Ok(Command::new(cargo_bin("azel-desktop-server")?)
        .args(args)
        .env("AZEL_HOME", path)
        .env("CODEX_HOME", path)
        .env("CLAUDE_CONFIG_DIR", path)
        .env("HOME", path)
        .current_dir(path)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?)
}

#[tokio::test]
async fn both_harnesses_share_the_tui_catalog_across_reassignment() {
    let home = tempfile::tempdir().unwrap();
    let path = home.path().canonicalize().unwrap();
    let mut child = server(&path).expect("start desktop helper");
    let mut input = child.stdin.take().unwrap();
    let mut output = BufReader::new(child.stdout.take().unwrap());
    let mut rpc = |method: &str, params: Value| {
        call(&mut input, &mut output, method, params).expect("read project reply")
    };
    let project =
        rpc("project/create", json!({"name":"Example", "roots":[path]}))["result"]["projectId"]
            .clone();
    let id = project.as_str().expect("created a project");
    let thread = "178c41cd-cced-4145-ab98-b097c7b3c182";
    for harness in ["codex", "claude", "antigravity"] {
        assert_eq!(
            rpc(
                "project/assign",
                json!({"projectId":id,"harness":harness,"threadId":thread})
            ),
            json!({"id":5,"result":{}})
        );
    }
    let catalog = azel_projects::Catalog::open(&path).await.unwrap();
    let codex_key = json!(["codex", "local", path]).to_string();
    let claude_key = json!(["claude", "local", path]).to_string();
    let antigravity_key =
        json!(["antigravity", "local", path.join(".gemini/antigravity-cli")]).to_string();
    let project_id = azel_projects::ProjectId(id.to_string());
    assert_eq!(
        catalog.membership(&codex_key, thread).await.unwrap(),
        Some(project_id.clone())
    );
    assert_eq!(
        catalog.membership(&claude_key, thread).await.unwrap(),
        Some(project_id.clone())
    );
    assert_eq!(
        catalog.membership(&antigravity_key, thread).await.unwrap(),
        Some(project_id.clone())
    );

    // A TUI edit made while the desktop client stays open must be visible.
    catalog.rename(&project_id, "Shared").await.unwrap();
    assert!(
        rpc(
            "project/assign",
            json!({"harness":"claude","threadId":thread})
        )
        .get("error")
        .is_some()
    );
    for harness in ["claude", "antigravity"] {
        rpc(
            "project/assign",
            json!({"projectId":null,"harness":harness,"threadId":thread}),
        );
    }
    let members = json!([{"harness":"codex","threadId":thread}]);
    assert_eq!(
        rpc("project/list", json!({})),
        json!({"id":5,"result":{"data":[{"id":id,"name":"Shared","color":null,"icon":null,"roots":[path],"members":members}]}})
    );
    rpc(
        "project/update",
        json!({"projectId":id,"color":"amber","icon":"desk-globe"}),
    );
    rpc("project/update", json!({"projectId":id,"name":"Renamed"}));
    let second = rpc(
        "project/create",
        json!({"name":"Next","color":"green","icon":"flask"}),
    )["result"]["projectId"]
        .clone();
    assert_eq!(
        rpc("project/list", json!({}))["result"]["data"],
        json!([
            {"id":id,"name":"Renamed","color":"amber","icon":"desk-globe","roots":[path],"members":members},
            {"id":second,"name":"Next","color":"green","icon":"flask","roots":[],"members":[]}
        ])
    );
    rpc("project/update", json!({"projectId":id,"icon":"emoji:🌿"}));
    assert_eq!(
        rpc("project/list", json!({}))["result"]["data"][0]["icon"],
        json!("emoji:🌿")
    );
    rpc("project/update", json!({"projectId":id,"color":"#047ABC"}));
    assert_eq!(
        rpc(
            "project/reorder",
            json!({"expected":[id,second],"ordered":[second,id]})
        ),
        json!({"id":5,"result":{}})
    );
    let reordered = catalog.projects().await.unwrap();
    assert_eq!(reordered[0].id.0, second);
    assert_eq!(reordered[1].id, project_id);
    assert_eq!(reordered[1].metadata["appearance.color"], "#047ABC");
    assert_eq!(
        rpc("project/list", json!({}))["result"]["data"][1]["members"],
        members
    );
    rpc("project/delete", json!({"projectId":id}));
    assert_eq!(catalog.membership(&codex_key, thread).await.unwrap(), None);

    // These invalid requests need neither an installed harness nor a login.
    assert!(
        rpc(
            "thread/start",
            json!({"cwd":path,"permissionMode":"unrecognized"})
        )
        .get("error")
        .is_some()
    );
    assert!(
        rpc("thread/read", json!({"threadId":"../example"}))
            .get("error")
            .is_some()
    );
    assert_eq!(rpc("missing", json!({}))["error"]["code"], -32601);
    // A session that was never opened has nothing queued and cannot be steered.
    assert_eq!(
        rpc("thread/queue/list", json!({"threadId":thread})),
        json!({"id":5,"result":{"data":[],"nextCursor":null}})
    );
    assert!(
        rpc(
            "turn/steer",
            json!({"threadId":thread,"expectedTurnId":"turn","input":[{"type":"text","text":"Hi","text_elements":[]}]})
        )
        .get("error")
        .is_some()
    );
    assert!(
        rpc(
            "thread/queue/delete",
            json!({"threadId":"../example","queuedSubmissionId":"queued"})
        )
        .get("error")
        .is_some()
    );
    drop(input);
    assert!(child.wait().unwrap().success());
}

#[test]
fn a_child_transcript_opens_directly_after_restart() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let parent_id = "6b17b0ef-715e-4a0d-93ea-648917151744";
    let project = home.join("projects/sample");
    let agents = project.join(parent_id).join("subagents");
    std::fs::create_dir_all(&agents).unwrap();
    let parent = [
        json!({"type":"user","uuid":"p1","sessionId":parent_id,"cwd":home,
            "message":{"role":"user","content":"Review this draft."}}),
        json!({"type":"assistant","uuid":"p2","parentUuid":"p1",
            "message":{"content":[{"type":"tool_use","id":"tool_1","name":"Agent",
                "input":{"subagent_type":"reviewer","description":"Read the draft."}}]}}),
        json!({"type":"user","uuid":"p3","parentUuid":"p2","toolUseResult":{"status":"completed","agentId":"a1234"},
            "message":{"content":[{"type":"tool_result","tool_use_id":"tool_1","content":"Done"}]}}),
    ];
    let delegated = [
        json!({"type":"user","uuid":"c1","isSidechain":true,"agentId":"a1234",
            "message":{"role":"user","content":"Read the draft."}}),
        json!({"type":"assistant","uuid":"c2","parentUuid":"c1","isSidechain":true,"agentId":"a1234",
            "message":{"id":"msg_1","model":"claude-haiku-5-5","content":[{"type":"text","text":"Read it."}]}}),
    ];
    let lines = |rows: &[Value]| {
        rows.iter()
            .map(|row| format!("{row}\n"))
            .collect::<String>()
    };
    std::fs::write(project.join(format!("{parent_id}.jsonl")), lines(&parent)).unwrap();
    std::fs::write(agents.join("agent-a1234.jsonl"), lines(&delegated)).unwrap();
    let read = |params| {
        let mut child = server(&home).expect("start desktop helper");
        let mut input = child.stdin.take().unwrap();
        let mut output = BufReader::new(child.stdout.take().unwrap());
        let reply =
            call(&mut input, &mut output, "thread/read", params).expect("read thread reply");
        drop(input);
        assert!(child.wait().unwrap().success());
        assert!(reply.get("error").is_none(), "{reply}");
        reply["result"]["thread"].clone()
    };
    let parent = read(json!({"threadId":parent_id,"includeTurns":true}));
    let child_id = parent["turns"][0]["items"]
        .as_array()
        .unwrap()
        .iter()
        .find_map(|item| item["receiverThreadIds"][0].as_str())
        .unwrap();
    let child = read(json!({"threadId":child_id,"parentThreadId":parent_id,"includeTurns":true}));
    assert_eq!(
        (
            &child["parentThreadId"],
            &child["model"],
            &child["agentRole"],
            &child["status"]["type"],
            &child["turns"][0]["status"],
            &child["turns"][0]["items"][1]["text"]
        ),
        (
            &json!(parent_id),
            &json!("claude-haiku-5-5"),
            &json!("reviewer"),
            &json!("idle"),
            &json!("completed"),
            &json!("Read it.")
        )
    );

    let mut helper = server(&home).unwrap();
    let mut input = helper.stdin.take().unwrap();
    let mut output = BufReader::new(helper.stdout.take().unwrap());
    for (method, archived) in [("thread/archive", true), ("thread/unarchive", false)] {
        assert_eq!(
            call(
                &mut input,
                &mut output,
                method,
                json!({"threadId": parent_id})
            )
            .unwrap()["result"],
            json!({})
        );
        let items = call(
            &mut input,
            &mut output,
            "thread/list",
            json!({"archived": archived}),
        )
        .unwrap();
        assert!(
            items["result"]["data"]
                .as_array()
                .unwrap()
                .iter()
                .any(|item| item["id"] == parent_id)
        );
    }
    drop(input);
    assert!(helper.wait().unwrap().success());
}

#[test]
fn the_antigravity_mode_answers_without_starting_antigravity() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let mut child = server_for(&path, &["antigravity"]).expect("start desktop helper");
    let mut input = child.stdin.take().unwrap();
    let mut output = BufReader::new(child.stdout.take().unwrap());
    let mut rpc = |method: &str, params: Value| {
        call(&mut input, &mut output, method, params).expect("read reply")
    };
    assert_eq!(
        rpc("account/rateLimits/read", json!({})),
        json!({"id":5,"result":{"rateLimits":null}})
    );
    // Unknown modes are refused before any conversation starts.
    assert_eq!(
        rpc(
            "thread/start",
            json!({"cwd":path,"permissionMode":"unknownMode"})
        )["error"]["message"],
        json!("Antigravity has no unknownMode permission mode")
    );
    assert_eq!(
        rpc("thread/queue/list", json!({"threadId":"never-opened"})),
        json!({"id":5,"result":{"data":[],"nextCursor":null}})
    );
    assert_eq!(
        rpc("thread/release", json!({"threadId":"never-opened"})),
        json!({"id":5,"result":{"released":true}})
    );
    assert_eq!(rpc("missing", json!({}))["error"]["code"], -32601);
    drop(input);
    assert!(child.wait().unwrap().success());
}

#[test]
fn malformed_start_requests_keep_their_wire_diagnostics() -> anyhow::Result<()> {
    for harness in ["claude", "antigravity"] {
        let temp = tempfile::tempdir()?;
        let mut child = server_for(temp.path(), &[harness])?;
        let mut input = child.stdin.take().unwrap();
        let mut output = BufReader::new(child.stdout.take().unwrap());
        for (method, name) in [("thread/start", "Start"), ("turn/start", "Turn")] {
            let response = call(&mut input, &mut output, method, json!([]))?;
            assert_eq!(
                response["error"],
                json!({
                    "code": -32602,
                    "message": format!("invalid type: sequence, expected struct {name}"),
                })
            );
        }
        drop(input);
        assert!(child.wait()?.success());
    }
    Ok(())
}

#[test]
fn queue_requests_share_validation_but_keep_native_thread_ids() -> anyhow::Result<()> {
    for harness in ["claude", "antigravity"] {
        let temp = tempfile::tempdir()?;
        let mut child = server_for(temp.path(), &[harness])?;
        let mut input = child.stdin.take().unwrap();
        let mut output = BufReader::new(child.stdout.take().unwrap());
        let mut rpc = |method: &str, params| call(&mut input, &mut output, method, params);

        // Validate the message before attempting to find a session. An invalid
        // submission must never start a new turn, even when the queue is idle.
        for (method, error) in [
            ("turn/steer", "turn input is empty"),
            ("thread/queue/add", "queued input is empty"),
            ("thread/queue/update", "queued input is empty"),
        ] {
            let params = json!({
                "threadId": "opaque", "queuedSubmissionId": "q", "expectedTurnId": "turn",
                "clientUserMessageId": "client", "input": [],
            });
            assert_eq!(
                rpc(method, params)?,
                json!({"id": 5, "error": {"code": -32000, "message": error}})
            );
        }

        let list = rpc("thread/queue/list", json!({"threadId": "opaque"}))?;
        if harness == "claude" {
            assert!(
                list["error"]["message"]
                    .as_str()
                    .unwrap()
                    .starts_with("invalid Claude session ID")
            );
        } else {
            assert_eq!(list, json!({"id":5,"result":{"data":[],"nextCursor":null}}));
        }
        let missing = rpc("thread/queue/list", json!({}))?;
        assert_eq!(missing["error"]["code"], -32602);
        let unknown = rpc("thread/queue/unknown", json!({}))?;
        assert_eq!(unknown["error"]["code"], -32601);
        drop(input);
        assert!(child.wait()?.success());
    }
    Ok(())
}

#[test]
fn an_unknown_harness_is_refused() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let mut child = server_for(&path, &["gemini"]).expect("start desktop helper");
    assert!(!child.wait().unwrap().success());
}

#[cfg(unix)]
#[test]
fn agent_channels_bind_roles_and_revoke_on_close() -> anyhow::Result<()> {
    let home = tempfile::tempdir()?;
    let mut hub = server_for(home.path(), &["agent-hub"])?;
    let mut input = hub.stdin.take().unwrap();
    let mut output = BufReader::new(hub.stdout.take().unwrap());
    let reply = call(&mut input, &mut output, "agents/open", json!({"count":32}))?;
    assert_eq!(reply["result"].as_object().unwrap().len(), 33);
    let endpoint = reply["result"]["a1"].as_str().unwrap();
    let mut child = server_for(home.path(), &["agent-mcp", endpoint])?;
    let mut child_in = child.stdin.take().unwrap();
    let mut child_out = BufReader::new(child.stdout.take().unwrap());
    for name in ["azel_review_request", "azel_answer_request"] {
        let request = json!({"name":name, "arguments":{"slot":"a1"}});
        let denied = call(&mut child_in, &mut child_out, "tools/call", request)?;
        assert_eq!(denied["result"]["isError"], true);
    }
    let spawn = json!({"name":"azel_spawn_agent","arguments":{"slot":"a1","task":"recursive"}});
    let rejected = call(&mut child_in, &mut child_out, "tools/call", spawn)?;
    assert_eq!(rejected["result"]["isError"], true);

    let args = json!({"to":"parent","message":"ready"});
    let message = json!({"name":"azel_send_message","arguments":args});
    writeln!(
        child_in,
        "{}",
        json!({"id":8,"method":"tools/call","params":message})
    )?;
    let mut line = String::new();
    output.read_line(&mut line)?;
    let request: Value = serde_json::from_str(&line)?;
    assert_eq!(
        request["params"],
        json!({"sender":"a1","name":"azel_send_message","arguments":args})
    );
    writeln!(input, "{}", json!({"id":request["id"],"result":{"seq":1}}))?;
    line.clear();
    child_out.read_line(&mut line)?;
    let answer: Value = serde_json::from_str(&line)?;
    assert_eq!(
        answer,
        json!({"id":8,"jsonrpc":"2.0","result":{"content":[{"type":"text","text":"{\"seq\":1}"}],"isError":false}})
    );
    drop(input);
    assert!(hub.wait()?.success());
    assert!(!Path::new(endpoint).exists());
    drop(child_in);
    assert!(child.wait()?.success());
    Ok(())
}
