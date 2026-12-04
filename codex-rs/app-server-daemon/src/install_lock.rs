//! Coordinates package selection with the shell and PowerShell installers.

use anyhow::Context;
use anyhow::Result;
use anyhow::anyhow;
use std::fs::OpenOptions;
use std::path::Path;
use std::time::Duration;
use tokio::time::sleep;

#[cfg(unix)]
pub(crate) mod directory;

pub(crate) struct InstallLock {
    _file: Option<tokio::fs::File>,
    directory: Option<std::path::PathBuf>,
    _directory_owner: Option<tempfile::TempDir>,
}

impl Drop for InstallLock {
    fn drop(&mut self) {
        if let Some(directory) = &self.directory {
            let _ = std::fs::remove_file(directory);
        }
    }
}

pub(crate) async fn acquire_install_lock(root: &Path) -> Result<InstallLock> {
    let lock = root.join("install.lock");
    let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
    #[cfg(unix)]
    let use_lockf = {
        // Match the installer so both processes coordinate on the same lock.
        let preferred = if cfg!(target_os = "macos") {
            "lockf"
        } else {
            "flock"
        };
        let choice = installer_lock_probe(preferred)?.status().await?;
        match choice.code() {
            Some(0) => true,
            Some(1) => false,
            Some(2) => {
                let directory = root.join("install.lock.d");
                // Publish complete metadata atomically. Older shell installers
                // immediately remove an empty lock directory as stale.
                let owner = tempfile::Builder::new()
                    .prefix("install-lock-")
                    .tempdir_in(root)?;
                std::fs::write(owner.path().join("pid"), std::process::id().to_string())?;
                let now = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)?
                    .as_secs();
                std::fs::write(owner.path().join("started_at"), now.to_string())?;
                // Lets waiters tell this daemon from a later process with its PID.
                if let Some(start) = directory::process_start(std::process::id()).await {
                    std::fs::write(owner.path().join("process_start"), start)?;
                }
                loop {
                    match std::os::unix::fs::symlink(owner.path(), &directory) {
                        Ok(()) => {
                            return Ok(InstallLock {
                                _file: None,
                                directory: Some(directory),
                                _directory_owner: Some(owner),
                            });
                        }
                        Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
                        Err(error) => {
                            return Err(error)
                                .context("failed to acquire daemon installer directory lock");
                        }
                    }
                    if directory::reclaim_abandoned(root, &directory)
                        .await
                        .context("failed to reclaim abandoned daemon installer directory lock")?
                    {
                        continue;
                    }
                    anyhow::ensure!(
                        tokio::time::Instant::now() < deadline,
                        "timed out waiting for daemon installer lock {}",
                        directory.display()
                    );
                    sleep(Duration::from_millis(50)).await;
                }
            }
            _ => return Err(anyhow!("failed to detect daemon installer lock tools")),
        }
    };
    let mut options = OpenOptions::new();
    options.create(true).truncate(false).write(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        options.share_mode(0);
    }
    loop {
        let acquired = options.open(&lock);
        #[cfg(unix)]
        let acquired = acquired.and_then(|file| {
            {
                use std::os::fd::AsRawFd;
                let result = if use_lockf {
                    unsafe { libc::lockf(file.as_raw_fd(), libc::F_TLOCK, 0) }
                } else {
                    unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) }
                };
                if result != 0 {
                    return Err(std::io::Error::last_os_error());
                }
            }
            Ok(file)
        });
        match acquired {
            Ok(file) => {
                return Ok(InstallLock {
                    _file: Some(tokio::fs::File::from_std(file)),
                    directory: None,
                    _directory_owner: None,
                });
            }
            Err(error)
                if error.kind() == std::io::ErrorKind::WouldBlock
                    || cfg!(windows)
                        && (error.raw_os_error() == Some(32)
                            || error.kind() == std::io::ErrorKind::PermissionDenied) => {}
            Err(error) => return Err(error).context("failed to acquire daemon installer lock"),
        }
        if tokio::time::Instant::now() >= deadline {
            return Err(anyhow!(
                "timed out waiting for daemon installer lock {}",
                lock.display()
            ));
        }
        sleep(Duration::from_millis(50)).await;
    }
}

/// Check the same descriptor-lock operation used by the installer. Older macOS
/// lockf versions need Perl for this, and both programs must fall back together.
#[cfg(unix)]
fn installer_lock_probe(preferred: &str) -> std::io::Result<tokio::process::Command> {
    const PROBE: &str = r#"
        tool=$1
        command -v "$tool" >/dev/null 2>&1 || tool=flock
        command -v "$tool" >/dev/null 2>&1 || exit 2
        exec 9<&0
        "$tool" 9 2>/dev/null ||
            perl -e 'open(my $fd, ">&=", 9) or exit 1; flock($fd, 2) or exit 1' 2>/dev/null ||
            exit 2
        [ "$tool" = lockf ]
    "#;
    let mut command = tokio::process::Command::new("/bin/sh");
    command.args(["-c", PROBE, "azel-lock-probe", preferred]);
    // Every probe gets a private inode so it never waits on a real install.
    command.stdin(tempfile::tempfile()?);
    Ok(command)
}

#[cfg(all(test, unix))]
mod tests {
    use super::installer_lock_probe;
    use std::os::unix::fs::PermissionsExt;

    #[tokio::test]
    async fn command_only_lockf_without_perl_uses_the_directory_lock() {
        let tools = tempfile::tempdir().unwrap();
        let lockf = tools.path().join("lockf");
        std::fs::write(&lockf, "#!/bin/sh\nexit 64\n").unwrap();
        std::fs::set_permissions(lockf, std::fs::Permissions::from_mode(0o755)).unwrap();
        let status = installer_lock_probe("lockf")
            .unwrap()
            .env("PATH", tools.path())
            .status()
            .await
            .unwrap();
        assert_eq!(status.code(), Some(2));
    }
}
