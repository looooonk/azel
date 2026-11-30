// The fake `claude` executables are shell scripts.
#![cfg(unix)]

use super::*;
use crate::version::supported_versions;
use pretty_assertions::assert_eq;
use std::os::unix::fs::PermissionsExt;

/// Writes an executable stand-in for `claude` that answers the probe commands.
fn fake_claude(dir: &Path, version_output: &str, help_output: &str) -> PathBuf {
    let path = dir.join("claude");
    let script = format!(
        "#!/bin/sh\ncase \"$1\" in\n--version) printf '%s\\n' '{version_output}' ;;\n--help) printf '%s\\n' '{help_output}' ;;\nesac\n"
    );
    std::fs::write(&path, script).expect("write fake claude");
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755))
        .expect("make fake claude executable");
    path
}

#[tokio::test]
async fn reads_the_release_from_the_executable() {
    let dir = tempfile::tempdir().expect("tempdir");
    let tested = supported_versions().tested;
    let path = fake_claude(dir.path(), &format!("{tested} (Claude Code)"), "");

    let binary = ClaudeCodeBinary::at_path(&path).await.expect("probe");

    assert_eq!(
        binary,
        ClaudeCodeBinary {
            path,
            version: tested
        }
    );
    assert_eq!(binary.compatibility(), Compatibility::Supported);
}

#[tokio::test]
async fn reports_output_that_is_not_a_version() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = fake_claude(dir.path(), "unexpected banner", "");

    let error = ClaudeCodeBinary::at_path(&path)
        .await
        .expect_err("banner is not a version");

    assert!(
        matches!(&error, ClaudeCodeError::UnrecognizedVersion { output, .. } if output == "unexpected banner"),
        "unexpected error: {error:?}"
    );
}

#[tokio::test]
async fn reports_a_missing_executable_as_a_spawn_failure() {
    let dir = tempfile::tempdir().expect("tempdir");

    let error = ClaudeCodeBinary::at_path(dir.path().join("absent"))
        .await
        .expect_err("absent executable");

    assert!(
        matches!(error, ClaudeCodeError::Spawn { .. }),
        "unexpected error: {error:?}"
    );
}

#[tokio::test]
async fn lists_required_flags_absent_from_help() {
    let dir = tempfile::tempdir().expect("tempdir");
    let help: Vec<&str> = REQUIRED_FLAGS
        .iter()
        .copied()
        .filter(|flag| *flag != "--fork-session")
        .collect();
    let path = fake_claude(
        dir.path(),
        &format!("{} (Claude Code)", supported_versions().tested),
        &help.join("\n  "),
    );
    let binary = ClaudeCodeBinary::at_path(&path).await.expect("probe");

    assert_eq!(
        binary.missing_flags().await.expect("help"),
        vec!["--fork-session"]
    );
}

#[test]
fn a_longer_flag_does_not_satisfy_a_shorter_one() {
    let help = "  -p, --print  Print the response\n  --permission-prompts <target>";
    let missing = missing_flags_in(help);

    assert!(!missing.contains(&"--print"));
    assert!(missing.contains(&"--permission-prompt-tool"));
}
