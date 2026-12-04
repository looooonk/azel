// The fake `claude` executables are shell scripts.
#![cfg(unix)]

use super::*;
use crate::protocol::ModelInfo;
use crate::protocol::PermissionRequest;
use crate::protocol::ResultMessage;
use crate::test_support::write_executable;
use crate::version::supported_versions;
use pretty_assertions::assert_eq;
use serde_json::Value;
use serde_json::json;
use std::path::Path;
use std::path::PathBuf;

/// A scripted stand-in for `claude` that records its arguments and input.
struct FakeClaude {
    binary: ClaudeCodeBinary,
    arguments: PathBuf,
    input: PathBuf,
}

impl FakeClaude {
    async fn new(dir: &Path, version: &str, session_body: &str) -> Self {
        let path = dir.join("claude");
        let arguments = dir.join("arguments.txt");
        let input = dir.join("input.jsonl");
        let script = format!(
            "#!/bin/sh\n\
             if [ \"$1\" = \"--version\" ]; then printf '%s\\n' '{version} (Claude Code)'; exit 0; fi\n\
             printf '%s\\n' \"$@\" > '{arguments}'\n\
             {session_body}\n",
            arguments = arguments.display(),
        );
        write_executable(&path, &script);
        let binary = ClaudeCodeBinary::at_path(&path).await.expect("probe fake");
        Self {
            binary,
            arguments,
            input,
        }
    }

    /// Replies to the handshake, raises an unsupported request and a
    /// permission prompt for each user turn, and finishes the turn once the
    /// prompt is answered.
    async fn conversational(dir: &Path) -> Self {
        let input = dir.join("input.jsonl");
        let body = format!(
            r#"while IFS= read -r line; do
  printf '%s\n' "$line" >> '{input}'
  case "$line" in
    *'"subtype":"initialize"'*)
      id=$(printf '%s' "$line" | sed 's/.*"request_id":"\([^"]*\)".*/\1/')
      printf '{{"type":"control_response","response":{{"subtype":"success","request_id":"%s","response":{{"models":[{{"value":"haiku","displayName":"Haiku 5.5"}}]}}}}}}\n' "$id" ;;
    *'"type":"user"'*)
      printf '%s\n' '{{"type":"control_request","request_id":"hook-1","request":{{"subtype":"hook_callback"}}}}'
      printf '%s\n' '{{"type":"control_request","request_id":"perm-1","request":{{"subtype":"can_use_tool","tool_name":"Write","tool_use_id":"toolu_1","input":{{"file_path":"a.txt"}}}}}}' ;;
    *'"request_id":"perm-1"'*)
      printf '%s\n' '{{"type":"result","subtype":"success","is_error":false,"session_id":"s","result":"done","num_turns":1}}' ;;
  esac
done"#,
            input = input.display(),
        );
        Self::new(dir, &supported_versions().tested.to_string(), &body).await
    }

    fn recorded_arguments(&self) -> Vec<String> {
        std::fs::read_to_string(&self.arguments)
            .expect("fake recorded its arguments")
            .lines()
            .map(String::from)
            .collect()
    }

    /// Lines the fake read from stdin, sorted so concurrent writes compare stably.
    fn recorded_input(&self) -> Vec<Value> {
        let mut lines: Vec<Value> = std::fs::read_to_string(&self.input)
            .expect("fake recorded its input")
            .lines()
            .map(|line| serde_json::from_str(line).expect("input is JSON"))
            .collect();
        lines.sort_by_key(Value::to_string);
        lines
    }
}

#[tokio::test]
async fn a_relative_claude_home_is_shared_across_project_directories() {
    const CHILD: &str = "AZEL_TEST_CHECK_RELATIVE_CLAUDE_HOME";
    if std::env::var_os(CHILD).is_none() {
        // The separate process lets this test change its environment and working
        // directory without affecting other tests running in the same binary.
        let dir = tempfile::tempdir().expect("temporary launch directory");
        let status = std::process::Command::new(std::env::current_exe().expect("test executable"))
            .args([
                "--exact",
                "session::tests::a_relative_claude_home_is_shared_across_project_directories",
            ])
            .env(CHILD, "1")
            .env("CLAUDE_CONFIG_DIR", "settings")
            .current_dir(dir.path())
            .status()
            .expect("run test subprocess");
        assert!(status.success());
        let observed = std::fs::read_to_string(dir.path().join("project/observed-home"))
            .expect("child environment");
        let launch_dir = dir.path().canonicalize().expect("launch directory");
        assert_eq!(Path::new(&observed), launch_dir.join("settings"));
        return;
    }

    let launch_dir = std::env::current_dir().expect("launch directory");
    let home = launch_dir.join("settings");
    let project = launch_dir.join("project");
    std::fs::create_dir(&home).expect("settings directory");
    std::fs::create_dir(&project).expect("project directory");
    assert_eq!(
        crate::ClaudeHome::locate().expect("Claude home").root(),
        home
    );
    let fake = FakeClaude::new(
        &launch_dir,
        &supported_versions().tested.to_string(),
        r#"printf '%s' "$CLAUDE_CONFIG_DIR" > observed-home"#,
    )
    .await;
    // The stand-in records its environment and exits during initialization.
    assert!(
        ClaudeCodeSession::start(&fake.binary, SessionLaunch::new(&project))
            .await
            .is_err()
    );
}

#[tokio::test]
async fn runs_a_turn_through_the_control_protocol() {
    let dir = tempfile::tempdir().expect("tempdir");
    let fake = FakeClaude::conversational(dir.path()).await;
    let launch = SessionLaunch::new(dir.path()).model("haiku");
    let mut session = ClaudeCodeSession::start(&fake.binary, launch.clone())
        .await
        .expect("session starts");

    assert_eq!(
        session.initialize_response().models,
        vec![ModelInfo {
            value: "haiku".to_string(),
            display_name: "Haiku 5.5".to_string(),
            description: String::new(),
            supports_effort: false,
            supported_effort_levels: Vec::new(),
            resolved_model: None,
            supports_fast_mode: false,
        }]
    );

    session
        .controller()
        .send_text("hello")
        .await
        .expect("send turn");
    let declined = session.next_message().await.expect("unsupported request");
    assert!(
        matches!(
            &declined,
            OutputMessage::ControlRequest(InboundControlRequest {
                request: HostRequest::Other { subtype, .. },
                ..
            }) if subtype == "hook_callback"
        ),
        "unexpected message: {declined:?}"
    );
    let prompt = session.next_message().await.expect("permission prompt");
    assert_eq!(
        prompt,
        OutputMessage::ControlRequest(InboundControlRequest {
            request_id: "perm-1".to_string(),
            request: HostRequest::CanUseTool(PermissionRequest {
                tool_name: "Write".to_string(),
                tool_use_id: "toolu_1".to_string(),
                input: json!({"file_path": "a.txt"}),
                display_name: None,
                description: None,
                permission_suggestions: Vec::new(),
                blocked_path: None,
                decision_reason: None,
            }),
        })
    );
    session
        .controller()
        .respond_to_permission(
            "perm-1",
            PermissionDecision::Allow {
                updated_input: json!({"file_path": "a.txt"}),
                updated_permissions: Vec::new(),
            },
        )
        .await
        .expect("answer prompt");
    let Some(OutputMessage::Result(ResultMessage {
        subtype, result, ..
    })) = session.next_message().await
    else {
        panic!("expected the turn result");
    };
    assert_eq!(
        (subtype.as_str(), result.as_deref()),
        ("success", Some("done"))
    );
    assert!(session.shutdown().await.expect("exit").success());

    let expected_arguments: Vec<String> = launch
        .arguments()
        .into_iter()
        .map(|argument| argument.into_string().expect("UTF-8"))
        .collect();
    assert_eq!(fake.recorded_arguments(), expected_arguments);
    let mut expected_input = vec![
        json!({"type": "control_request", "request_id": "azel-1", "request": {"subtype": "initialize"}}),
        json!({"type": "user", "message": {"role": "user", "content": "hello"}, "parent_tool_use_id": null, "session_id": ""}),
        json!({"type": "control_response", "response": {"subtype": "error", "request_id": "hook-1", "error": "Azel does not support the `hook_callback` request"}}),
        json!({"type": "control_response", "response": {"subtype": "success", "request_id": "perm-1", "response": {"behavior": "allow", "updatedInput": {"file_path": "a.txt"}}}}),
    ];
    expected_input.sort_by_key(Value::to_string);
    assert_eq!(fake.recorded_input(), expected_input);
}

#[tokio::test]
async fn refuses_releases_older_than_the_minimum() {
    let dir = tempfile::tempdir().expect("tempdir");
    let fake = FakeClaude::new(dir.path(), "1.0.0", "exit 0").await;

    let Err(error) = ClaudeCodeSession::start(&fake.binary, SessionLaunch::new(dir.path())).await
    else {
        panic!("an old release must be refused");
    };

    assert!(
        matches!(
            &error,
            ClaudeCodeError::UnsupportedVersion { found, minimum }
                if found.to_string() == "1.0.0" && *minimum == supported_versions().minimum
        ),
        "unexpected error: {error:?}"
    );
}

#[tokio::test]
async fn names_a_working_directory_that_is_gone() {
    let dir = tempfile::tempdir().expect("tempdir");
    let fake = FakeClaude::new(
        dir.path(),
        &supported_versions().tested.to_string(),
        "exit 0",
    )
    .await;
    let missing = dir.path().join("moved-away");
    let file = dir.path().join("claude");

    let mut failures = Vec::new();
    for cwd in [&missing, &file] {
        let Err(error) = ClaudeCodeSession::start(&fake.binary, SessionLaunch::new(cwd)).await
        else {
            panic!("a session cannot start outside a directory");
        };
        failures.push(match error {
            ClaudeCodeError::WorkingDirectory { path, source } => (path, source.kind()),
            other => panic!("unexpected error: {other:?}"),
        });
    }

    assert_eq!(
        failures,
        vec![
            (missing, std::io::ErrorKind::NotFound),
            (file, std::io::ErrorKind::NotADirectory),
        ]
    );
}

#[tokio::test]
async fn explains_an_exit_during_the_handshake_with_stderr() {
    let dir = tempfile::tempdir().expect("tempdir");
    let fake = FakeClaude::new(
        dir.path(),
        &supported_versions().tested.to_string(),
        "read -r line\nprintf '%s\\n' 'Not logged in. Run claude auth login.' >&2\nexit 1",
    )
    .await;

    let Err(error) = ClaudeCodeSession::start(&fake.binary, SessionLaunch::new(dir.path())).await
    else {
        panic!("the handshake must fail");
    };

    assert!(
        matches!(
            &error,
            ClaudeCodeError::SessionClosed { stderr } if stderr == "Not logged in. Run claude auth login."
        ),
        "unexpected error: {error:?}"
    );
}
