//! Helpers shared by this crate's unit tests.

// The helpers rely on `sh`.
#![cfg(unix)]

use std::io::Write;
use std::path::Path;
use std::process::Command;
use std::process::Stdio;

/// Writes an executable script at `path`.
///
/// A short-lived `sh` process writes the file, so this test process never holds
/// it open for writing. Otherwise a concurrent test that forks could inherit that
/// descriptor, and Linux would refuse to run the script with "Text file busy".
pub(crate) fn write_executable(path: &Path, contents: &str) {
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
