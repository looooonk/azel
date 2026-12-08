//! A scripted stand-in for `claude`, for tests that drive whole sessions
//! through a host.
//!
//! The stand-in answers the handshake and control requests, and treats a
//! user message by the words in it:
//!
//! - `HOLD` starts a turn that runs until it is interrupted.
//! - `ASK` raises a permission prompt and ends the turn once it is answered.
//! - `WITHDRAW` raises a permission prompt, withdraws it, and holds the turn.
//! - `EXIT` exits with an error, after the message was stored.
//! - `CRASH` exits with an error before anything was stored.
//! - Anything else gets a short reply.
//!
//! Like Claude Code, it stores a session's transcript on its first message,
//! unless it was started with `--no-session-persistence`. Of such a session
//! it keeps only a folder with a record of each subagent, as Claude Code
//! does: the stand-in writes one on every message and one more as it exits,
//! for a subagent that was still finishing.

// The stand-in is a shell script.
#![cfg(unix)]

use super::ClaudeHost;
use super::Setup;
use super::warmup::Timing;
use crate::HostEvent;
use azel_claude_code::ClaudeHome;
use azel_claude_code::supported_versions;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::ServerRequest;
use codex_app_server_protocol::UserInput;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::io::Write;
use std::path::Path;
use std::path::PathBuf;
use std::process::Command;
use std::process::Stdio;
use std::time::Duration;
use tokio::sync::mpsc;

/// How long a test waits for something the stand-in should cause.
const PATIENCE: Duration = Duration::from_secs(20);

const SCRIPT: &str = r#"#!/bin/sh
if [ "$1" = "--version" ]; then printf '%s\n' '@VERSION@ (Claude Code)'; exit 0; fi
if [ "$1" = "--help" ]; then printf '%s\n' '@HELP@'; exit 0; fi
printf '%s\n' "$*" >> '@DIR@/launches'
sid=""; prev=""; persist=1; ran_subagent=0
subagent() {
  mkdir -p "@DIR@/home/projects/p/$sid/subagents"
  printf '{"agentType":"general-purpose"}\n' > "@DIR@/home/projects/p/$sid/subagents/agent-$1.meta.json"
}
leave() {
  if [ "$ran_subagent" = 1 ]; then subagent last; fi
  printf 'x\n' >> '@DIR@/exits'
}
trap leave EXIT
for arg in "$@"; do
  case "$prev" in
    --session-id) sid="$arg" ;;
    --resume) [ -n "$sid" ] || sid="$arg" ;;
  esac
  [ "$arg" = "--no-session-persistence" ] && persist=0
  prev="$arg"
done
sleep @START_DELAY@
reply() {
  printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":%s}}\n' "$1" "$2"
}
result() {
  printf '{"type":"result","subtype":"%s","is_error":%s,"session_id":"%s","result":"done","num_turns":1}\n' "$1" "$2" "$sid"
}
ask() {
  printf '%s\n' '{"type":"control_request","request_id":"perm-1","request":{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"toolu_1","input":{"command":"ls"}}}'
}
held=0
while IFS= read -r line; do
  printf '%s\n' "$line" >> '@DIR@/input'
  id=$(printf '%s' "$line" | sed -n 's/.*"request_id":"\([^"]*\)".*/\1/p')
  case "$line" in
    *'"subtype":"initialize"'*) reply "$id" '{"models":[{"value":"haiku","displayName":"Haiku"}]}' ;;
    *'"subtype":"interrupt"'*)
      reply "$id" '{}'
      if [ "$held" = 1 ]; then held=0; result error_during_execution true; fi ;;
    *'"subtype":"get_usage"'*)
      reply "$id" '{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":25,"resets_at":"2026-12-03T22:59:59+00:00"},"limits":[{"group":"weekly","percent":40,"scope":{"model":{"display_name":"Fable"}}}]}}' ;;
    *'"type":"control_request"'*) reply "$id" '{}' ;;
    *'"type":"control_response"'*) result success false ;;
    *'"type":"user"'*)
      case "$line" in *CRASH*) exit 3 ;; esac
      if [ "$persist" = 1 ]; then
        printf '{"type":"user","uuid":"u-%s","sessionId":"%s","cwd":"%s","message":{"role":"user","content":"hello"}}\n' "$sid" "$sid" "$PWD" >> "@DIR@/home/projects/p/$sid.jsonl"
      else
        subagent first
        ran_subagent=1
      fi
      case "$line" in
        *EXIT*) exit 3 ;;
        *HOLD*) held=1 ;;
        *ASK*) ask ;;
        *WITHDRAW*)
          ask
          printf '%s\n' '{"type":"control_cancel_request","request_id":"perm-1"}'
          held=1 ;;
        *)
          if [ "$held" = 0 ]; then
            printf '{"type":"assistant","session_id":"%s","uuid":"a1","message":{"id":"msg_1","model":"claude-haiku-5-5","content":[{"type":"text","text":"Hello"}],"usage":{"input_tokens":1,"output_tokens":1}}}\n' "$sid"
            result success false
          fi ;;
      esac ;;
  esac
done
"#;

/// How a stand-in differs from a healthy, tested Claude Code.
pub(crate) struct Fake {
    pub(crate) version: String,
    /// A required flag the stand-in's `--help` leaves out.
    pub(crate) missing_flag: Option<&'static str>,
    /// Seconds the stand-in takes to start, as `sleep` reads them.
    pub(crate) start_delay: &'static str,
    pub(crate) timing: Timing,
    /// Whether the stand-in is installed before the host is created.
    pub(crate) installed: bool,
}

impl Default for Fake {
    fn default() -> Self {
        Self {
            version: supported_versions().tested.to_string(),
            missing_flag: None,
            start_delay: "0",
            timing: Timing {
                retry_delay: Duration::ZERO,
                ..Timing::default()
            },
            installed: true,
        }
    }
}

/// A host wired to a stand-in `claude` and to stores in a temporary folder.
pub(crate) struct FakeClaude {
    dir: tempfile::TempDir,
    script: String,
    pub(crate) host: ClaudeHost,
    events: mpsc::UnboundedReceiver<HostEvent>,
}

impl FakeClaude {
    pub(crate) fn new() -> Self {
        Self::with(Fake::default())
    }

    pub(crate) fn with(fake: Fake) -> Self {
        let dir = tempfile::tempdir().expect("temp dir");
        let root = dir.path();
        for folder in ["home/projects/p", "azel", "work"] {
            std::fs::create_dir_all(root.join(folder)).expect("create folder");
        }
        let help: Vec<&str> = azel_claude_code::REQUIRED_FLAGS
            .iter()
            .copied()
            .filter(|flag| Some(*flag) != fake.missing_flag)
            .collect();
        let script = SCRIPT
            .replace("@VERSION@", &fake.version)
            .replace("@HELP@", &help.join(" "))
            .replace("@START_DELAY@", fake.start_delay)
            .replace("@DIR@", &root.display().to_string());
        let (host, events) = ClaudeHost::with_setup(
            &root.join("azel"),
            Setup {
                home: Some(ClaudeHome::at(root.join("home"))),
                claude_path: Some(root.join("claude")),
                timing: fake.timing,
            },
        );
        let claude = Self {
            dir,
            script,
            host,
            events,
        };
        if fake.installed {
            claude.install();
        }
        claude
    }

    /// Puts the stand-in where the host looks for `claude`.
    pub(crate) fn install(&self) {
        write_executable(&self.dir.path().join("claude"), &self.script);
    }

    /// A working directory for sessions.
    pub(crate) fn cwd(&self) -> AbsolutePathBuf {
        self.dir(/*name*/ "work")
    }

    /// A folder under the test's temporary folder, created if needed.
    pub(crate) fn dir(&self, name: &str) -> AbsolutePathBuf {
        let path = self.dir.path().join(name);
        std::fs::create_dir_all(&path).expect("create folder");
        AbsolutePathBuf::try_from(path).expect("absolute path")
    }

    /// Where Azel keeps its own store.
    pub(crate) fn azel_home(&self) -> PathBuf {
        self.dir.path().join("azel")
    }

    /// The stand-in's Claude home.
    pub(crate) fn home(&self) -> PathBuf {
        self.dir.path().join("home")
    }

    /// Every file, folder, and link in the Claude home, by its path there.
    /// Links are listed, not followed.
    pub(crate) fn home_entries(&self) -> Vec<PathBuf> {
        let home = self.home();
        let mut folders = vec![home.clone()];
        let mut entries = Vec::new();
        while let Some(folder) = folders.pop() {
            for entry in std::fs::read_dir(&folder).expect("list a folder") {
                let entry = entry.expect("folder entry");
                let path = entry.path();
                if entry.file_type().expect("entry type").is_dir() {
                    folders.push(path.clone());
                }
                entries.push(path.strip_prefix(&home).expect("in the home").to_path_buf());
            }
        }
        entries.sort();
        entries
    }

    /// Stores a session as Claude Code would, with one prompt in it.
    pub(crate) fn store_session(&self, id: &str) {
        let record = serde_json::json!({
            "type": "user", "uuid": format!("u-{id}"), "sessionId": id,
            "cwd": self.cwd().as_path(), "timestamp": "2026-12-01T10:00:00Z",
            "message": {"role": "user", "content": "An earlier prompt"},
        });
        std::fs::write(self.transcript(id), format!("{record}\n")).expect("write transcript");
    }

    pub(crate) fn transcript(&self, id: &str) -> PathBuf {
        self.dir
            .path()
            .join("home/projects/p")
            .join(format!("{id}.jsonl"))
    }

    /// The command line of each process started so far.
    pub(crate) fn launches(&self) -> Vec<String> {
        self.lines(/*file*/ "launches")
    }

    /// How many started processes have exited.
    pub(crate) fn exits(&self) -> usize {
        self.lines(/*file*/ "exits").len()
    }

    /// Every line the stand-ins have read, in order.
    pub(crate) fn input(&self) -> Vec<String> {
        self.lines(/*file*/ "input")
    }

    fn lines(&self, file: &str) -> Vec<String> {
        std::fs::read_to_string(self.dir.path().join(file))
            .unwrap_or_default()
            .lines()
            .map(String::from)
            .collect()
    }

    /// Waits until `done` holds, such as for a process to exit.
    pub(crate) async fn until(&self, what: &str, done: impl Fn(&Self) -> bool) {
        let waited = tokio::time::timeout(PATIENCE, async {
            while !done(self) {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await;
        assert!(waited.is_ok(), "timed out waiting until {what}");
    }

    /// Collects what the host reports, as short descriptions, up to and
    /// including the first one that starts with `last`.
    pub(crate) async fn events_until(&mut self, last: &str) -> Vec<String> {
        let mut seen = Vec::new();
        loop {
            let event = tokio::time::timeout(PATIENCE, self.events.recv()).await;
            let Ok(Some(event)) = event else {
                panic!("timed out waiting for `{last}` after {seen:#?}");
            };
            seen.push(describe(&event));
            if seen.last().is_some_and(|event| event.starts_with(last)) {
                return seen;
            }
        }
    }

    /// What the host has reported and not yet been asked about.
    pub(crate) fn pending_events(&mut self) -> Vec<String> {
        let mut seen = Vec::new();
        while let Ok(event) = self.events.try_recv() {
            seen.push(describe(&event));
        }
        seen
    }
}

/// A user message of plain text.
pub(crate) fn text(text: &str) -> Vec<UserInput> {
    vec![UserInput::Text {
        text: text.to_string(),
        text_elements: Vec::new(),
    }]
}

/// A short description of something a host reported.
fn describe(event: &HostEvent) -> String {
    let notification = match event {
        HostEvent::Notification(notification) => notification.as_ref(),
        HostEvent::Request(request) => {
            return match request.as_ref() {
                ServerRequest::CommandExecutionRequestApproval { request_id, .. } => {
                    format!("request {request_id}")
                }
                other => format!("request {other:?}").chars().take(40).collect(),
            };
        }
    };
    match notification {
        ServerNotification::TurnStarted(_) => "turn started".to_string(),
        ServerNotification::TurnCompleted(completed) => {
            format!("turn completed {:?}", completed.turn.status)
        }
        ServerNotification::ItemStarted(started) => match &started.item.payload {
            codex_app_server_protocol::ThreadItemPayload::UserMessage { content, .. } => {
                format!("user message {}", input_text(content))
            }
            _ => "item started".to_string(),
        },
        ServerNotification::ItemCompleted(_) => "item completed".to_string(),
        ServerNotification::ThreadStatusChanged(changed) => format!("status {:?}", changed.status),
        ServerNotification::ThreadQueueChanged(_) => "queue changed".to_string(),
        ServerNotification::ServerRequestResolved(resolved) => {
            format!("resolved {}", resolved.request_id)
        }
        ServerNotification::Warning(warning) => format!("warning {}", warning.message),
        ServerNotification::AccountRateLimitsUpdated(updated) => format!(
            "rate limits {}",
            updated
                .rate_limits
                .limit_name
                .as_deref()
                .unwrap_or_default()
        ),
        ServerNotification::Error(error) => format!("error {}", error.error.message),
        other => format!("{other:?}").chars().take(40).collect(),
    }
}

fn input_text(input: &[UserInput]) -> String {
    input
        .iter()
        .filter_map(|item| match item {
            UserInput::Text { text, .. } => Some(text.as_str()),
            _ => None,
        })
        .collect()
}

/// Writes an executable script at `path`.
///
/// A short-lived `sh` process writes the file, so this test process never holds
/// it open for writing. Otherwise a concurrent test that forks could inherit that
/// descriptor, and Linux would refuse to run the script with "Text file busy".
fn write_executable(path: &Path, contents: &str) {
    let mut writer = Command::new("sh")
        .args(["-c", "cat > \"$1\" && chmod 755 \"$1\"", "sh"])
        .arg(path)
        .stdin(Stdio::piped())
        .spawn()
        .expect("start sh to write the script");
    writer
        .stdin
        .take()
        .expect("sh stdin")
        .write_all(contents.as_bytes())
        .expect("send the script to sh");
    assert!(
        writer.wait().expect("wait for sh").success(),
        "sh failed to write {}",
        path.display()
    );
}
