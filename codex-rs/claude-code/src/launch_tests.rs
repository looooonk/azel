use super::*;
use pretty_assertions::assert_eq;

fn strings(arguments: Vec<OsString>) -> Vec<String> {
    arguments
        .into_iter()
        .map(|argument| argument.into_string().expect("UTF-8 argument"))
        .collect()
}

fn headless() -> Vec<String> {
    HEADLESS_ARGUMENTS.iter().map(ToString::to_string).collect()
}

#[test]
fn a_new_session_keeps_claude_code_defaults() {
    assert_eq!(strings(SessionLaunch::new("/work").arguments()), headless());
}

#[test]
fn a_fork_resumes_the_source_into_a_new_session() {
    let launch = SessionLaunch::new("/work")
        .fork("source-session")
        .model("haiku")
        .effort("low")
        .permission_mode(PermissionMode::AcceptEdits)
        .setting_sources([SettingSource::Project, SettingSource::Local]);

    let mut expected = headless();
    expected.extend(
        [
            "--resume",
            "source-session",
            "--model",
            "haiku",
            "--effort",
            "low",
            "--permission-mode",
            "acceptEdits",
            "--setting-sources",
            "project,local",
            "--fork-session",
        ]
        .map(String::from),
    );
    assert_eq!(strings(launch.arguments()), expected);
}

#[test]
fn resuming_and_choosing_an_id_use_their_own_flags() {
    let mut resume = headless();
    resume.extend(["--resume", "existing"].map(String::from));
    assert_eq!(
        strings(SessionLaunch::new("/work").resume("existing").arguments()),
        resume
    );

    let mut chosen = headless();
    chosen.extend(["--session-id", "chosen"].map(String::from));
    assert_eq!(
        strings(
            SessionLaunch::new("/work")
                .with_session_id("chosen")
                .arguments()
        ),
        chosen
    );
}

#[test]
fn a_named_fork_keeps_its_source() {
    let launch = SessionLaunch::new("/work")
        .fork("source-session")
        .with_session_id("copy-session");

    let mut expected = headless();
    expected.extend(
        [
            "--resume",
            "source-session",
            "--session-id",
            "copy-session",
            "--fork-session",
        ]
        .map(String::from),
    );
    assert_eq!(strings(launch.arguments()), expected);
}

#[test]
fn additional_directories_and_ephemeral_sessions_add_their_flags() {
    let launch = SessionLaunch::new("/work")
        .fork("source-session")
        .with_session_id("copy-session")
        .additional_dirs(["/work/docs", "/data/--odd name"])
        .ephemeral();

    let mut expected = headless();
    expected.extend(
        [
            "--resume",
            "source-session",
            "--session-id",
            "copy-session",
            "--fork-session",
            "--no-session-persistence",
            "--add-dir",
            "/work/docs",
            "--add-dir",
            "/data/--odd name",
        ]
        .map(String::from),
    );
    assert_eq!(strings(launch.arguments()), expected);
}

#[test]
fn a_fork_can_end_at_an_earlier_reply() {
    let launch = SessionLaunch::new("/work")
        .fork("source-session")
        .with_session_id("copy-session")
        .resume_at("reply-uuid");

    let mut expected = headless();
    expected.extend(
        [
            "--resume",
            "source-session",
            "--session-id",
            "copy-session",
            "--fork-session",
            "--resume-session-at",
            "reply-uuid",
        ]
        .map(String::from),
    );
    assert_eq!(strings(launch.arguments()), expected);
}
