use super::process_start;
use super::reclaim_abandoned;
use pretty_assertions::assert_eq;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::path::PathBuf;

/// `process_start` in `scripts/install.sh`. The installer compares its output
/// with the record beside a lock byte for byte.
const INSTALLER_PROCESS_START: &str = r#"process_start() {
    if [ -r "/proc/$1/stat" ]; then
        sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -d ' ' -f 20
    else
        LC_ALL=C TZ=UTC0 ps -o lstart= -p "$1" 2>/dev/null || true
    fi
}"#;

/// Publishes a lock as the installer and the daemon do: a link to a private
/// directory that already describes the owner.
fn linked_lock(root: &Path, owner: &[(&str, &str)]) -> PathBuf {
    let directory = root.join(".install-lock.abc123");
    std::fs::create_dir(&directory).expect("owner directory");
    describe_owner(&directory, owner);
    let lock = root.join("install.lock.d");
    std::os::unix::fs::symlink(&directory, &lock).expect("lock link");
    lock
}

/// Publishes a lock as older installers did: a directory that receives its
/// owner only after it exists.
fn directory_lock(root: &Path, owner: &[(&str, &str)]) -> PathBuf {
    let lock = root.join("install.lock.d");
    std::fs::create_dir(&lock).expect("lock directory");
    describe_owner(&lock, owner);
    lock
}

fn describe_owner(directory: &Path, owner: &[(&str, &str)]) {
    for (name, content) in owner {
        std::fs::write(directory.join(name), content).expect("owner record");
    }
}

/// Backdates the entry itself, never the directory a link points at.
fn expire(entry: &Path) {
    let path = std::ffi::CString::new(entry.as_os_str().as_bytes()).expect("lock path");
    let epoch = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    let result = unsafe {
        libc::utimensat(
            libc::AT_FDCWD,
            path.as_ptr(),
            [epoch, epoch].as_ptr(),
            libc::AT_SYMLINK_NOFOLLOW,
        )
    };
    assert_eq!(result, 0, "{}", std::io::Error::last_os_error());
}

/// Returns the PID of a process that has exited and been reaped.
fn exited_pid() -> String {
    let mut child = std::process::Command::new("true")
        .spawn()
        .expect("short-lived process");
    let pid = child.id();
    child.wait().expect("reap process");
    pid.to_string()
}

fn entries(directory: &Path) -> Vec<String> {
    let mut names = std::fs::read_dir(directory)
        .expect("read directory")
        .map(|entry| {
            entry
                .expect("entry")
                .file_name()
                .into_string()
                .expect("name")
        })
        .collect::<Vec<_>>();
    names.sort();
    names
}

#[tokio::test]
async fn reclaims_expired_lock_whose_owner_directory_is_gone() {
    let root = tempfile::tempdir().expect("root");
    let lock = root.path().join("install.lock.d");
    std::os::unix::fs::symlink(root.path().join(".install-lock.abc123"), &lock).expect("lock link");

    assert!(!reclaim_abandoned(root.path(), &lock).await.expect("young"));
    assert_eq!(entries(root.path()), ["install.lock.d"]);

    expire(&lock);
    assert!(
        reclaim_abandoned(root.path(), &lock)
            .await
            .expect("expired")
    );
    assert_eq!(entries(root.path()), Vec::<String>::new());
}

#[tokio::test]
async fn reclaims_expired_lock_whose_pid_belongs_to_a_later_process() {
    let root = tempfile::tempdir().expect("root");
    let pid = std::process::id().to_string();
    let lock = linked_lock(
        root.path(),
        &[("pid", &pid), ("process_start", "an earlier process\n")],
    );
    expire(&lock);

    assert!(
        reclaim_abandoned(root.path(), &lock)
            .await
            .expect("reclaim")
    );
    assert_eq!(entries(root.path()), Vec::<String>::new());
}

#[tokio::test]
async fn reclaims_expired_lock_of_exited_owner() {
    let exited = exited_pid();
    for publish in [linked_lock, directory_lock] {
        let root = tempfile::tempdir().expect("root");
        let lock = publish(root.path(), &[("pid", &exited)]);
        expire(&lock);

        assert!(
            reclaim_abandoned(root.path(), &lock)
                .await
                .expect("reclaim")
        );
        assert_eq!(entries(root.path()), Vec::<String>::new());
    }
}

#[tokio::test]
async fn reclaims_expired_directory_that_never_received_an_owner() {
    let root = tempfile::tempdir().expect("root");
    let lock = directory_lock(root.path(), &[]);
    expire(&lock);

    assert!(
        reclaim_abandoned(root.path(), &lock)
            .await
            .expect("reclaim")
    );
    assert_eq!(entries(root.path()), Vec::<String>::new());
}

#[tokio::test]
async fn keeps_expired_lock_of_live_owner() {
    let pid = std::process::id();
    let start = process_start(pid).await.expect("own start record");
    let pid = pid.to_string();
    // The installer ends its record with a newline; the daemon does not.
    let recorded = format!("{start}\n");
    let owners: [&[(&str, &str)]; 3] = [
        &[("pid", &pid), ("process_start", &recorded)],
        &[("pid", &pid), ("process_start", &start)],
        // Without a start record the owner cannot be verified and is trusted.
        &[("pid", &pid)],
    ];
    for owner in owners {
        for publish in [linked_lock, directory_lock] {
            let root = tempfile::tempdir().expect("root");
            let lock = publish(root.path(), owner);
            expire(&lock);
            let published = entries(root.path());

            assert!(!reclaim_abandoned(root.path(), &lock).await.expect("keep"));
            assert_eq!(entries(root.path()), published);
            assert_eq!(std::fs::read_to_string(lock.join("pid")).expect("pid"), pid);
        }
    }
}

#[tokio::test]
async fn keeps_lock_of_exited_owner_within_the_grace() {
    let exited = exited_pid();
    for publish in [linked_lock, directory_lock] {
        let root = tempfile::tempdir().expect("root");
        let lock = publish(root.path(), &[("pid", &exited)]);
        let published = entries(root.path());

        assert!(!reclaim_abandoned(root.path(), &lock).await.expect("keep"));
        assert_eq!(entries(root.path()), published);
    }
}

#[tokio::test]
async fn unlinks_expired_lock_without_removing_foreign_directories() {
    let exited = exited_pid();
    let outside = tempfile::tempdir().expect("outside");
    let root = tempfile::tempdir().expect("root");
    let releases = root.path().join("releases");
    for target in [outside.path().join(".install-lock.abc123"), releases] {
        std::fs::create_dir(&target).expect("target");
        std::fs::write(target.join("pid"), &exited).expect("pid");
        let lock = root.path().join("install.lock.d");
        std::os::unix::fs::symlink(&target, &lock).expect("lock link");
        expire(&lock);

        assert!(
            reclaim_abandoned(root.path(), &lock)
                .await
                .expect("reclaim")
        );
        assert!(lock.symlink_metadata().is_err());
        assert_eq!(entries(&target), ["pid"]);
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn only_one_waiter_reclaims_an_abandoned_lock() {
    let root = tempfile::tempdir().expect("root");
    let lock = linked_lock(root.path(), &[("pid", &exited_pid())]);
    expire(&lock);

    let waiters = (0..8).map(|_| {
        let root = root.path().to_path_buf();
        let lock = lock.clone();
        tokio::spawn(async move { reclaim_abandoned(&root, &lock).await })
    });
    let mut reclaimed = 0;
    for waiter in futures::future::join_all(waiters).await {
        if waiter.expect("waiter").expect("reclaim") {
            reclaimed += 1;
        }
    }

    assert_eq!(reclaimed, 1);
    assert_eq!(entries(root.path()), Vec::<String>::new());
}

#[tokio::test]
async fn start_record_matches_the_installer() {
    let root = tempfile::tempdir().expect("root");
    let pid = std::process::id();
    let record = root.path().join("process_start");
    std::fs::write(&record, process_start(pid).await.expect("own start record")).expect("record");

    // Judge the record the way the installer does before it reclaims a lock.
    let script = format!(
        "{INSTALLER_PROCESS_START}\nrecorded=$(cat \"$1\")\nrunning=$(process_start \"$2\")\n[ -n \"$running\" ] && [ \"$recorded\" = \"$running\" ]"
    );
    let status = std::process::Command::new("/bin/sh")
        .args(["-c", &script, "sh"])
        .arg(&record)
        .arg(pid.to_string())
        .status()
        .expect("run installer comparison");
    assert!(status.success(), "installer would not recognize the daemon");
}
