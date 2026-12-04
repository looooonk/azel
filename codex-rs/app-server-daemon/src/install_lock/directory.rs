//! Recovers the `install.lock.d` fallback lock shared with `scripts/install.sh`.
//!
//! Hosts without `flock` or `lockf` coordinate through this entry. It is a
//! symlink to a private directory describing its owner, or a plain directory
//! from an older installer, which may never have received an owner. An owner
//! that died leaves the entry behind, so waiters remove it once it is old
//! enough and provably ownerless.

use std::path::Path;
use std::time::Duration;

/// How long an entry may lack a live owner before it is reclaimed. The
/// installer uses the same grace, which also covers a creator that has not
/// published its PID yet.
const STALE_AFTER: Duration = Duration::from_secs(600);

/// Name prefixes of the private directories the daemon and the installer
/// point the lock at.
const OWNER_PREFIXES: [&str; 2] = ["install-lock-", ".install-lock."];

/// Returns the start record of `pid` as the installer writes it beside a lock.
///
/// Records are compared verbatim, so this mirrors `process_start` in
/// `scripts/install.sh`: the start tick from procfs where it exists, otherwise
/// the `ps` start timestamp including its padding. `None` means the start
/// cannot be determined.
pub(super) async fn process_start(pid: u32) -> Option<String> {
    let start = match std::fs::read_to_string(format!("/proc/{pid}/stat")) {
        // The command name may itself contain ") ", so split at the last one.
        Ok(stat) => stat.rsplit_once(") ")?.1.split(' ').nth(19)?.to_string(),
        Err(_) => {
            let output = tokio::process::Command::new("ps")
                .args(["-o", "lstart=", "-p", &pid.to_string()])
                .env("LC_ALL", "C")
                .env("TZ", "UTC0")
                .output()
                .await
                .ok()?;
            String::from_utf8(output.stdout)
                .ok()?
                .trim_end_matches('\n')
                .to_string()
        }
    };
    (!start.is_empty()).then_some(start)
}

/// Removes the lock at `lock` when its owner is gone.
///
/// Returns whether a lock was removed, in which case the caller may take the
/// lock at once. A lock that vanished meanwhile, or that is not abandoned,
/// is left to its owner.
///
/// # Errors
///
/// Fails when the entry cannot be moved inside `root` or removed.
pub(super) async fn reclaim_abandoned(root: &Path, lock: &Path) -> std::io::Result<bool> {
    if !is_abandoned(lock).await {
        return Ok(false);
    }
    // Move the entry aside before deleting it. Only one waiter wins the
    // rename, and a lock that replaced the judged one is noticed while it can
    // still be handed back. The installer moves locks to its own
    // `.install-lock-reclaimed.<pid>`, so this name stays distinct from it.
    let holding = tempfile::Builder::new()
        .prefix(".install-lock-reclaimed-by-daemon.")
        .tempdir_in(root)?;
    let held = holding.path().join("lock");
    match std::fs::rename(lock, &held) {
        Ok(()) => {}
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        Err(error) => return Err(error),
    }
    if !is_abandoned(&held).await {
        std::fs::rename(&held, lock)?;
        return Ok(false);
    }
    remove(root, &held)?;
    Ok(true)
}

/// Removes a lock entry, and the private owner directory in `root` that a
/// symlink entry points at.
///
/// # Errors
///
/// Fails when the entry or its owner directory cannot be removed.
pub(crate) fn remove(root: &Path, entry: &Path) -> std::io::Result<()> {
    // Resolve the owner first: once the link is gone nothing names it. A link
    // to anywhere else is only unlinked.
    let owner = std::fs::canonicalize(entry).ok().filter(|owner| {
        owner.parent() == std::fs::canonicalize(root).ok().as_deref()
            && owner
                .file_name()
                .and_then(std::ffi::OsStr::to_str)
                .is_some_and(|name| OWNER_PREFIXES.iter().any(|prefix| name.starts_with(prefix)))
    });
    // A symlink is unlinked rather than followed.
    std::fs::remove_dir_all(entry)?;
    if let Some(owner) = owner {
        std::fs::remove_dir_all(owner)?;
    }
    Ok(())
}

/// Reports whether the entry at `lock` is past its grace and has no live owner.
async fn is_abandoned(lock: &Path) -> bool {
    // Age the entry itself: the directory behind a link may be gone.
    let expired = std::fs::symlink_metadata(lock)
        .and_then(|metadata| metadata.modified())
        .ok()
        .and_then(|modified| modified.elapsed().ok())
        .is_some_and(|age| age >= STALE_AFTER);
    if !expired {
        return false;
    }
    let pid = std::fs::read_to_string(lock.join("pid"))
        .ok()
        .and_then(|pid| pid.trim().parse::<libc::pid_t>().ok())
        .filter(|pid| *pid > 0);
    let Some(pid) = pid else {
        return true;
    };
    if unsafe { libc::kill(pid, 0) } != 0
        && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH)
    {
        return true;
    }
    // The PID is in use. Only a start record written with the lock can tell
    // its owner from a later process, so a lock without one stays trusted.
    let Ok(recorded) = std::fs::read_to_string(lock.join("process_start")) else {
        return false;
    };
    let recorded = recorded.trim_end_matches('\n');
    !recorded.is_empty()
        && process_start(pid.unsigned_abs())
            .await
            .is_some_and(|running| running != recorded)
}

#[cfg(test)]
#[path = "directory_tests.rs"]
mod tests;
