#![cfg(unix)]

use super::*;
use crate::test_support::write_executable;
use pretty_assertions::assert_eq;

#[test]
fn reads_the_version_agy_prints() {
    assert_eq!(parse_version("1.5.26\n"), Some("1.5.26".to_string()));
    assert_eq!(
        parse_version("agy v1.6.0 (darwin)"),
        Some("1.6.0".to_string())
    );
    assert_eq!(parse_version("no version here"), None);
}

#[test]
fn compares_releases_numerically() {
    assert_eq!(compare_versions("1.5.26", "1.5.9"), Ordering::Greater);
    assert_eq!(compare_versions("1.5.26", "1.5.26"), Ordering::Equal);
    assert_eq!(compare_versions("1.4.99", "1.5.0"), Ordering::Less);
}

#[test]
fn finds_agy_where_the_installer_puts_it() {
    let home = tempfile::tempdir().unwrap();
    let bin = home.path().join(".local/bin");
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::write(bin.join("agy"), "").unwrap();
    assert_eq!(installer_location(Some(home.path())), Some(bin.join("agy")));
}

#[tokio::test]
async fn accepts_a_release_with_acp() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("agy");
    write_executable(
        &path,
        "#!/bin/sh\n\
         if [ \"$1\" = --version ]; then echo 1.5.26; exit 0; fi\n\
         echo 'Start the Agent Client Protocol (ACP) stdio server'\n",
    );
    let binary = AntigravityBinary::at_path(&path).await.unwrap();
    assert_eq!(binary.version(), "1.5.26");
    assert!(!binary.is_newer_than_tested());
}

#[tokio::test]
async fn refuses_a_release_without_acp() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("agy");
    write_executable(
        &path,
        "#!/bin/sh\n\
         if [ \"$1\" = --version ]; then echo 1.0.0; exit 0; fi\n\
         echo 'unknown command: acp' >&2; exit 2\n",
    );
    let error = AntigravityBinary::at_path(&path).await.unwrap_err();
    assert!(matches!(error, AntigravityError::NoAcp { ref version, .. } if version == "1.0.0"));
}
