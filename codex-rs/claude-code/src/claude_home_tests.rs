use super::*;

#[cfg(unix)]
#[test]
fn session_scan_recognizes_a_larger_replacement_file() {
    let dir = tempfile::tempdir().expect("test directory");
    let path = dir.path().join("chat.jsonl");
    fs::write(&path, "{\"type\":\"ai-title\",\"aiTitle\":\"old\"}\n").unwrap();
    let mut scan = SessionScan::new(path.clone());
    assert_eq!(scan.refresh().unwrap().title(), Some("old"));
    let replacement = dir.path().join("new.jsonl");
    fs::write(
        &replacement,
        "{\"type\":\"ai-title\",\"aiTitle\":\"longer replacement\"}\n",
    )
    .unwrap();
    fs::rename(replacement, &path).unwrap();
    assert_eq!(scan.refresh().unwrap().title(), Some("longer replacement"));
}

use pretty_assertions::assert_eq;
use serde_json::Value;
use serde_json::json;
use std::time::Duration;

const FIRST: &str = "11111111-1111-4111-8111-111111111111";
const SECOND: &str = "22222222-2222-4222-8222-222222222222";

fn write_transcript(path: &Path, records: &[Value], modified: SystemTime) {
    let mut text: String = records.iter().map(|record| format!("{record}\n")).collect();
    // A partially written final line, as left by a running session.
    text.push_str("{\"type\":\"assistant\",\"mess");
    fs::create_dir_all(path.parent().expect("transcript parent")).expect("create project dir");
    fs::write(path, text).expect("write transcript");
    fs::File::options()
        .write(true)
        .open(path)
        .and_then(|file| file.set_modified(modified))
        .expect("set modified time");
}

#[test]
fn lists_sessions_with_titles_and_metadata() {
    let home = tempfile::tempdir().expect("tempdir");
    let projects = home.path().join("projects");
    let older = SystemTime::UNIX_EPOCH + Duration::from_secs(1_800_000_000);
    let newer = older + Duration::from_secs(60);
    let first = projects.join("-work-azel").join(format!("{FIRST}.jsonl"));
    write_transcript(
        &first,
        &[
            json!({"type": "permission-mode", "permissionMode": "default", "sessionId": FIRST}),
            json!({"type": "user", "isMeta": true, "cwd": "/work/azel", "timestamp": "2026-11-29T10:00:00.000Z",
                   "entrypoint": "cli", "version": "2.1.330", "gitBranch": "main",
                   "message": {"role": "user", "content": "<local-command-caveat>ignored</local-command-caveat>"}}),
            json!({"type": "user", "cwd": "/work/azel", "timestamp": "2026-11-29T10:00:01.000Z",
                   "entrypoint": "cli", "version": "2.1.330", "gitBranch": "main",
                   "message": {"role": "user", "content": "\nFix the build\nthen run the tests"}}),
            json!({"type":"user", "timestamp":"2026-11-29T10:00:03.000Z", "message":{"content":"One more thing"}}),
            json!({"type":"user", "timestamp":"2026-11-29T10:00:04.000Z", "message":{"content":[{"type":"tool_result","content":"ok"}]}}),
            json!({"type": "assistant", "timestamp": "2026-11-29T10:00:05.000Z", "version": "2.1.332",
                   "message": {"role": "assistant", "content": [{"type": "text", "text": "Done."}]}}),
            json!({"type": "ai-title", "aiTitle": "Fix the build", "sessionId": FIRST}),
        ],
        older,
    );
    // Subagent transcripts belong to their parent session.
    write_transcript(
        &projects
            .join("-work-azel")
            .join(FIRST)
            .join("subagents/agent-a1.jsonl"),
        &[json!({"type": "user", "isSidechain": true})],
        newer,
    );
    let second = projects.join("-work-other").join(format!("{SECOND}.jsonl"));
    write_transcript(
        &second,
        &[
            json!({"type": "user", "cwd": "/work/other", "timestamp": "2026-11-30T08:00:00.000Z", "entrypoint": "claude-desktop",
                   "message": {"role": "user", "content": [{"type": "tool_result", "content": "x"}, {"type": "text", "text": "Hello there"}]}}),
            json!({"type": "ai-title", "aiTitle": "Greeting"}),
            json!({"type": "custom-title", "customTitle": "Renamed by me"}),
        ],
        newer,
    );

    let sessions = ClaudeHome::at(home.path())
        .list_sessions()
        .expect("list sessions");

    assert_eq!(
        sessions,
        vec![
            StoredSession {
                id: SECOND.to_string(),
                transcript: second,
                cwd: Some(PathBuf::from("/work/other")),
                custom_title: Some("Renamed by me".to_string()),
                ai_title: Some("Greeting".to_string()),
                first_prompt: Some("Hello there".to_string()),
                git_branch: None,
                entrypoint: Some("claude-desktop".to_string()),
                claude_code_version: None,
                started_at: Some("2026-11-30T08:00:00.000Z".to_string()),
                updated_at: Some("2026-11-30T08:00:00.000Z".to_string()),
                last_prompt_at: Some("2026-11-30T08:00:00.000Z".to_string()),
                modified: newer,
            },
            StoredSession {
                id: FIRST.to_string(),
                transcript: first,
                cwd: Some(PathBuf::from("/work/azel")),
                custom_title: None,
                ai_title: Some("Fix the build".to_string()),
                first_prompt: Some("Fix the build".to_string()),
                git_branch: Some("main".to_string()),
                entrypoint: Some("cli".to_string()),
                claude_code_version: Some("2.1.332".to_string()),
                started_at: Some("2026-11-29T10:00:00.000Z".to_string()),
                updated_at: Some("2026-11-29T10:00:05.000Z".to_string()),
                last_prompt_at: Some("2026-11-29T10:00:03.000Z".to_string()),
                modified: older,
            },
        ]
    );
    assert_eq!(
        sessions
            .iter()
            .map(StoredSession::title)
            .collect::<Vec<_>>(),
        vec![Some("Renamed by me"), Some("Fix the build")]
    );
}

fn session_file(home: &Path, id: &str) -> PathBuf {
    home.join("projects")
        .join("-work")
        .join(format!("{id}.jsonl"))
}

#[test]
fn markup_prompts_and_ai_titles_name_a_session() {
    let home = tempfile::tempdir().expect("tempdir");
    let modified = SystemTime::UNIX_EPOCH + Duration::from_secs(1_800_000_000);
    let markup = session_file(home.path(), FIRST);
    write_transcript(
        &markup,
        &[
            json!({"type": "user", "timestamp": "2026-11-29T10:00:00.000Z",
                   "message": {"content": "<system-reminder>\nBe brief.\n</system-reminder>"}}),
            json!({"type": "user", "timestamp": "2026-11-29T10:00:01.000Z",
                   "message": {"content": "<html> Please explain"}}),
            json!({"type": "user", "timestamp": "2026-11-29T10:00:02.000Z",
                   "message": {"content": "[Request interrupted by user]"}}),
            json!({"type": "user", "timestamp": "2026-11-29T10:00:03.000Z",
                   "isCompactSummary": true, "message": {"content": "Earlier conversation summary"}}),
        ],
        modified,
    );
    let titled = session_file(home.path(), SECOND);
    write_transcript(
        &titled,
        &[
            json!({"type": "user", "timestamp": "2026-11-29T11:00:00.000Z",
                   "message": {"content": [{"type": "image", "source": {"type": "base64", "data": "AAAA"}}]}}),
            json!({"type": "ai-title", "aiTitle": "A picture"}),
        ],
        modified,
    );

    let sessions = ClaudeHome::at(home.path())
        .list_sessions()
        .expect("list sessions");
    assert_eq!(
        sessions
            .iter()
            .map(|session| (
                session.title(),
                session.first_prompt.as_deref(),
                session.last_prompt_at.as_deref()
            ))
            .collect::<Vec<_>>(),
        vec![
            (
                Some("<html> Please explain"),
                Some("<html> Please explain"),
                Some("2026-11-29T10:00:01.000Z")
            ),
            (Some("A picture"), None, None),
        ]
    );
}

#[test]
fn an_invalid_byte_does_not_hide_a_session() {
    let home = tempfile::tempdir().expect("tempdir");
    let path = session_file(home.path(), FIRST);
    fs::create_dir_all(path.parent().expect("project")).expect("create project dir");
    let mut bytes = b"{\"type\":\"user\",\"message\":{\"content\":\"Fix the build\"}}\n".to_vec();
    bytes.extend(b"{\"type\":\"assistant\",\"version\":\"2.1.332\",\"note\":\"");
    bytes.extend([0xff, b'"', b'}', b'\n']);
    fs::write(&path, bytes).expect("write transcript");

    let session = StoredSession::read(path).expect("read");
    assert_eq!(
        (
            session.first_prompt.as_deref(),
            session.claude_code_version.as_deref()
        ),
        (Some("Fix the build"), Some("2.1.332"))
    );
}

#[cfg(unix)]
#[test]
fn an_unreadable_project_folder_does_not_hide_other_sessions() {
    use std::os::unix::fs::PermissionsExt;

    let home = tempfile::tempdir().expect("tempdir");
    let healthy = session_file(home.path(), FIRST);
    write_transcript(
        &healthy,
        &[json!({"type": "user", "message": {"content": "Hello"}})],
        SystemTime::UNIX_EPOCH + Duration::from_secs(1_800_000_000),
    );
    let locked = home.path().join("projects").join("-locked");
    fs::create_dir_all(&locked).expect("create locked project");
    fs::write(home.path().join("projects").join("notes.txt"), "stray").expect("stray file");
    fs::set_permissions(&locked, fs::Permissions::from_mode(0o000)).expect("lock project");

    let claude = ClaudeHome::at(home.path());
    let listed = claude.list_sessions().map(|sessions| {
        sessions
            .into_iter()
            .map(|session| session.id)
            .collect::<Vec<_>>()
    });
    let found = claude.transcript_path(FIRST);
    fs::set_permissions(&locked, fs::Permissions::from_mode(0o755)).expect("unlock project");

    assert_eq!(
        (listed.expect("list"), found.expect("find")),
        (vec![FIRST.to_string()], Some(healthy))
    );
}

#[test]
fn a_scan_reads_only_what_was_appended() {
    let home = tempfile::tempdir().expect("tempdir");
    let path = session_file(home.path(), FIRST);
    fs::create_dir_all(path.parent().expect("project")).expect("create project dir");
    let first = "{\"type\":\"user\",\"timestamp\":\"2026-11-29T10:00:00.000Z\",\"message\":{\"content\":\"One\"}}\n";
    let unfinished = "{\"type\":\"custom-title\",\"customTitle\":\"Na";
    fs::write(&path, format!("{first}{unfinished}")).expect("write transcript");

    let mut scan = SessionScan::new(path.clone());
    let before = scan.refresh().expect("scan").clone();
    fs::write(
        &path,
        format!(
            "{first}{unfinished}med\"}}\n{{\"type\":\"user\",\"timestamp\":\"2026-11-29T10:05:00.000Z\",\"message\":{{\"content\":\"Two\"}}}}\n"
        ),
    )
    .expect("append");
    let after = scan.refresh().expect("rescan").clone();

    assert_eq!(
        (
            before.custom_title,
            before.last_prompt_at.as_deref(),
            after.custom_title.as_deref(),
            after.first_prompt.as_deref(),
            after.last_prompt_at.as_deref(),
        ),
        (
            None,
            Some("2026-11-29T10:00:00.000Z"),
            Some("Named"),
            Some("One"),
            Some("2026-11-29T10:05:00.000Z"),
        )
    );
    assert_eq!(&after, &StoredSession::read(path.clone()).expect("read"));

    // A transcript replaced by a shorter one is summarized from the start.
    fs::write(
        &path,
        "{\"type\":\"user\",\"message\":{\"content\":\"New\"}}\n",
    )
    .expect("replace");
    assert_eq!(
        scan.refresh().expect("rescan").first_prompt.as_deref(),
        Some("New")
    );
}

#[test]
fn a_home_without_sessions_lists_nothing() {
    let home = tempfile::tempdir().expect("tempdir");
    let claude = ClaudeHome::at(home.path());

    assert_eq!(claude.list_sessions().expect("list"), Vec::new());
    assert_eq!(claude.running_sessions().expect("running"), Vec::new());
}

#[test]
fn reads_the_running_session_registry_but_not_key_files() {
    let home = tempfile::tempdir().expect("tempdir");
    let registry = home.path().join("sessions");
    fs::create_dir_all(&registry).expect("create registry");
    fs::write(
        registry.join("4242.json"),
        json!({"pid": 4242, "sessionId": FIRST, "cwd": "/work/azel", "status": "busy", "name": "Fix the build",
               "kind": "interactive", "entrypoint": "cli", "version": "2.1.332", "peerProtocol": 3})
        .to_string(),
    )
    .expect("write registry entry");
    fs::write(
        registry.join("4242.0123abcd.key"),
        "{\"pid\": 1, \"sessionId\": \"secret\"}",
    )
    .expect("write key file");
    fs::write(registry.join("7.json"), "not json").expect("write broken entry");

    assert_eq!(
        ClaudeHome::at(home.path())
            .running_sessions()
            .expect("running sessions"),
        vec![RunningSession {
            pid: 4242,
            session_id: FIRST.to_string(),
            cwd: Some(PathBuf::from("/work/azel")),
            status: Some("busy".to_string()),
            name: Some("Fix the build".to_string()),
            kind: Some("interactive".to_string()),
            entrypoint: Some("cli".to_string()),
            version: Some("2.1.332".to_string()),
        }]
    );
}
