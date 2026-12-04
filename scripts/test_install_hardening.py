#!/usr/bin/env python3
"""Regression tests for how scripts/install.sh lays out and maintains an install.

Every test installs fixture archives into its own temporary home, so nothing
outside that directory is read or changed.
"""

import contextlib
import fcntl
import json
import os
import platform
import shutil
import signal
import subprocess
import tarfile
import tempfile
import time
import unittest
from collections.abc import Iterator
from pathlib import Path
from typing import Optional


REPOSITORY_ROOT = Path(__file__).resolve().parent.parent
INSTALLER = REPOSITORY_ROOT / "scripts/install.sh"
OLDEST = "0.1.0-alpha.1"
PREVIOUS = "0.1.0-alpha.2"
LATEST = "0.1.0-alpha.3"
EXECUTABLES = (
    "bin/codex",
    "bin/codex-exec-server",
    "bin/codex-code-mode-host",
    "codex-path/rg",
    "codex-resources/bwrap",
)
# The installer runs this from the staged package while it holds the lock, so
# a test can keep it there by creating the file named by MOCK_CODEX_HOLD.
CODEX = """#!/bin/sh
if [ "${{1:-}}" = --version ] && [ -e "${{MOCK_CODEX_HOLD:-}}" ]; then
    : >"$MOCK_CODEX_HOLD.entered"
    while [ -e "$MOCK_CODEX_HOLD" ]; do sleep 0.1; done
fi
printf 'azel {version}\\n'
"""
TEN_MINUTE_GRACE = 20 * 60
# Settings of the developer's own shell that would redirect an install.
INHERITED_SETTINGS = ("AZEL_", "CODEX_", "XDG_", "CDPATH", "GH_TOKEN", "GITHUB_TOKEN")


def host_target() -> str:
    """Returns the release target the installer selects on this machine."""
    targets = {
        ("Darwin", "arm64"): "aarch64-apple-darwin",
        ("Darwin", "x86_64"): "x86_64-apple-darwin",
        ("Linux", "aarch64"): "aarch64-unknown-linux-musl",
        ("Linux", "x86_64"): "x86_64-unknown-linux-musl",
    }
    return targets[(platform.system(), platform.machine())]


class InstallerTestCase(unittest.TestCase):
    """Runs the installer against local fixture archives in an isolated home."""

    def setUp(self) -> None:
        temporary_directory = tempfile.TemporaryDirectory()
        self.addCleanup(temporary_directory.cleanup)
        self.root = Path(temporary_directory.name)
        self.target = host_target()
        self.home = self.root / "home"
        self.home.mkdir()
        self.install_root = self.root / "install"
        self.bin_dir = self.root / "bin"
        self.temporary = self.root / "tmp"
        self.temporary.mkdir()
        self.archives = 0

    def release_name(self, version: str) -> str:
        """Returns the directory name the installer gives `version`."""
        return f"{version}-{self.target}"

    def release(self, version: str, root: Optional[Path] = None) -> Path:
        """Returns where `version` is stored under `root`."""
        return (root or self.install_root) / "releases" / self.release_name(version)

    def selected(self, root: Optional[Path] = None) -> str:
        """Returns the name of the release that `current` selects."""
        return ((root or self.install_root) / "current").resolve().name

    def package(
        self,
        package: Path,
        version: str,
        *,
        omit: tuple[str, ...] = (),
        target: Optional[str] = None,
    ) -> Path:
        """Writes the files of a `version` package, except `omit`, to `package`."""
        for name in EXECUTABLES:
            if name in omit:
                continue
            contents = "#!/bin/sh\nexit 0\n"
            if name == "bin/codex":
                contents = CODEX.format(version=version)
            self.write_executable(package / name, contents)
        (package / "licenses").mkdir()
        (package / "licenses/NOTICE").write_text("fixture notice\n")
        manifest = {
            "name": "azel",
            "target": target or self.target,
            "version": version,
        }
        (package / "codex-package.json").write_text(
            json.dumps(manifest, indent=2, sort_keys=True) + "\n"
        )
        return package

    def archive(self, version: str, *, omit: tuple[str, ...] = ()) -> Path:
        """Builds a release archive for `version` without the `omit` files."""
        self.archives += 1
        directory = self.root / "archives" / str(self.archives)
        package = self.package(directory / "azel-package", version, omit=omit)
        archive = directory / f"azel-package-{self.target}.tar.gz"
        with tarfile.open(archive, "w:gz") as output:
            output.add(package, arcname=package.name)
        return archive

    def plant(self, version: str, *, target: Optional[str] = None) -> Path:
        """Places a release as an installer without retention would have."""
        name = f"{version}-{target or self.target}"
        return self.package(
            self.install_root / "releases" / name, version, target=target
        )

    def releases(self, root: Optional[Path] = None) -> list[str]:
        """Returns the names of everything stored under `root`'s releases."""
        directory = (root or self.install_root) / "releases"
        return sorted(path.name for path in directory.iterdir())

    def environment(self, overrides: Optional[dict[str, str]] = None) -> dict[str, str]:
        """Returns an environment that confines the installer to the fixture."""
        environment = {
            name: value
            for name, value in os.environ.items()
            if not name.startswith(INHERITED_SETTINGS)
        }
        environment |= {
            "HOME": str(self.home),
            "CODEX_HOME": str(self.home / ".codex"),
            "AZEL_INSTALL_ROOT": str(self.install_root),
            "AZEL_BIN_DIR": str(self.bin_dir),
            "TMPDIR": str(self.temporary),
        }
        return environment | (overrides or {})

    def install(
        self,
        version: str,
        *,
        archive: Optional[Path] = None,
        env: Optional[dict[str, str]] = None,
        cwd: Optional[Path] = None,
    ) -> subprocess.CompletedProcess[str]:
        """Installs `version`, from a complete fixture archive by default."""
        environment = self.environment(env)
        environment["AZEL_ARCHIVE_PATH"] = str(archive or self.archive(version))
        return subprocess.run(
            ["sh", str(INSTALLER), "--version", version],
            capture_output=True,
            cwd=cwd,
            env=environment,
            text=True,
        )

    def install_ok(self, version: str, **options) -> subprocess.CompletedProcess[str]:
        """Installs `version` and fails the test unless the installer succeeds."""
        result = self.install(version, **options)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result

    def start_install(
        self, version: str, *, env: Optional[dict[str, str]] = None
    ) -> subprocess.Popen[str]:
        """Starts installing `version` in a process group of its own."""
        environment = self.environment(env)
        environment["AZEL_ARCHIVE_PATH"] = str(self.archive(version))
        process = subprocess.Popen(
            ["sh", str(INSTALLER), "--version", version],
            env=environment,
            start_new_session=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
        )
        self.addCleanup(self.stop, process)
        return process

    def start_held_install(
        self, version: str, *, env: Optional[dict[str, str]] = None
    ) -> tuple[subprocess.Popen[str], Path]:
        """Starts an install and waits until it holds the lock.

        Returns the process and the hold file whose removal lets it finish.
        """
        self.archives += 1
        hold = self.root / f"hold-{self.archives}"
        hold.write_text("")
        process = self.start_install(
            version, env=(env or {}) | {"MOCK_CODEX_HOLD": str(hold)}
        )
        self.wait_until(Path(f"{hold}.entered").exists, process)
        return process, hold

    def finish(self, process: subprocess.Popen[str]) -> None:
        """Fails the test unless the installer ends successfully."""
        _, stderr = process.communicate(timeout=60)
        self.assertEqual(process.returncode, 0, stderr)

    def wait_until(self, condition, process: subprocess.Popen[str]) -> None:
        """Waits for `condition` while the installer `process` keeps running."""
        deadline = time.monotonic() + 30
        while not condition():
            self.assertIsNone(process.poll(), "the installer ended early")
            self.assertLess(time.monotonic(), deadline, "the installer stalled")
            time.sleep(0.05)

    @staticmethod
    def stop(process: subprocess.Popen[str]) -> None:
        """Ends an installer that is still running, and everything it started."""
        # Once the installer has been reaped, its PID may belong to another group.
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()
        if process.stderr is not None:
            process.stderr.close()

    def leftovers(self, root: Optional[Path] = None) -> list[str]:
        """Returns the names of unfinished stages and locks under `root`."""
        root = root or self.install_root
        return sorted(
            path.name
            for pattern in ("releases/.install.*", "install.lock.d", ".install-lock*")
            for path in root.glob(pattern)
        )

    def write_executable(self, path: Path, contents: str) -> Path:
        """Writes an executable script and returns its path."""
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(contents)
        path.chmod(0o755)
        return path

    def tools_without(self, *names: str) -> str:
        """Returns a PATH that offers the system's tools except `names`."""
        tools = self.root / f"tools-without-{'-'.join(names)}"
        tools.mkdir()
        for directory in ("/usr/bin", "/bin", "/usr/sbin", "/sbin"):
            for tool in Path(directory).iterdir():
                link = tools / tool.name
                if tool.name not in names and not link.is_symlink():
                    link.symlink_to(tool)
        return str(tools)

    @contextlib.contextmanager
    def in_use(self, release: Path) -> Iterator[None]:
        """Keeps `release` in use in a way the installer's check can observe."""
        binary = release / "bin/codex"
        if platform.system() == "Linux":
            # The installer compares each process's executable, so run one.
            shutil.copyfile(shutil.which("sleep"), binary)
            process = subprocess.Popen([str(binary), "60"])
            try:
                yield
            finally:
                process.kill()
                process.wait()
        else:
            # macOS refuses to run a copy of a system binary. lsof reports an
            # open file the same way as a running executable.
            with binary.open("rb"):
                yield

    def launch(
        self, launcher: Path, *, env: Optional[dict[str, str]] = None, cwd: Path
    ) -> str:
        """Returns the version the launcher reports when started from `cwd`."""
        return subprocess.check_output(
            [str(launcher), "--version"],
            cwd=cwd,
            env=self.environment(env),
            text=True,
        )


class InstallRootTest(InstallerTestCase):
    def test_relative_root_works_from_another_directory(self) -> None:
        # The shell reports its working directory with symlinks resolved here,
        # because the test changes directory without updating PWD.
        work = self.root.resolve() / "work"
        elsewhere = self.root / "elsewhere"
        work.mkdir()
        elsewhere.mkdir()
        relative = {"AZEL_INSTALL_ROOT": "package-root", "AZEL_BIN_DIR": "launchers"}

        result = self.install_ok(LATEST, env=relative, cwd=work)

        root = work / "package-root"
        self.assertEqual(self.selected(root), self.release_name(LATEST))
        self.assertTrue(os.path.isabs(os.readlink(root / "current")))
        self.assertIn(f"installed to {work}/launchers/azel", result.stdout)
        # The variable is often still exported when the launcher runs later.
        self.assertEqual(
            self.launch(work / "launchers/azel", env=relative, cwd=elsewhere),
            f"azel {LATEST}\n",
        )
        self.assertFalse((elsewhere / "package-root").exists())

    def test_cdpath_does_not_redirect_a_relative_root(self) -> None:
        work = self.root / "work"
        decoy = self.root / "decoy"
        work.mkdir()
        (decoy / "package-root").mkdir(parents=True)

        self.install_ok(
            LATEST,
            env={"AZEL_INSTALL_ROOT": "package-root", "CDPATH": str(decoy)},
            cwd=work,
        )

        self.assertEqual(
            self.selected(work / "package-root"), self.release_name(LATEST)
        )
        self.assertEqual(list((decoy / "package-root").iterdir()), [])

    def test_update_remembers_where_the_launcher_was_installed(self) -> None:
        selected_bin = self.root / "user's tools"
        self.install_ok(PREVIOUS, env={"AZEL_BIN_DIR": str(selected_bin)})
        # Stand in for the CLI invoking its updater with the launcher's environment.
        self.write_executable(
            self.release(PREVIOUS) / "bin/codex", '#!/bin/sh\nexec sh "$@"\n'
        )
        launcher = selected_bin / "azel"
        environment = self.environment({"AZEL_ARCHIVE_PATH": str(self.archive(LATEST))})
        environment.pop("AZEL_BIN_DIR")
        subprocess.run(
            [str(launcher), str(INSTALLER), "--version", LATEST],
            cwd=self.home,
            env=environment,
            check=True,
            capture_output=True,
        )
        self.assertFalse((self.home / ".local/bin/azel").exists())
        self.assertEqual(self.launch(launcher, cwd=self.home), f"azel {LATEST}\n")

    def test_symlinked_root_survives_moving_its_target(self) -> None:
        storage = self.root / "storage"
        storage.mkdir()
        self.install_root.symlink_to(storage)

        self.install_ok(LATEST)

        logical = str(self.release(LATEST))
        self.assertEqual(os.readlink(self.install_root / "current"), logical)
        self.assertNotIn(str(storage), (self.bin_dir / "azel").read_text())
        relocated = storage.rename(self.root / "relocated")
        self.install_root.unlink()
        self.install_root.symlink_to(relocated)
        self.assertEqual(
            self.launch(self.bin_dir / "azel", cwd=self.root), f"azel {LATEST}\n"
        )

    def test_launcher_follows_an_absolute_root_override(self) -> None:
        other = self.root / "other"
        self.install_ok(PREVIOUS)
        self.install_ok(LATEST, env={"AZEL_INSTALL_ROOT": str(other)})

        self.assertEqual(
            self.launch(
                self.bin_dir / "azel",
                env={"AZEL_INSTALL_ROOT": str(self.install_root)},
                cwd=self.root,
            ),
            f"azel {PREVIOUS}\n",
        )


class RepairTest(InstallerTestCase):
    def reinstall_after(self, damage) -> Path:
        """Installs LATEST, applies `damage` to it, and installs it again."""
        self.install_ok(LATEST)
        release = self.release(LATEST)
        damage(release)
        self.install_ok(LATEST)
        self.assertEqual(self.leftovers(), [])
        self.assertEqual(
            self.launch(self.bin_dir / "azel", cwd=self.root), f"azel {LATEST}\n"
        )
        return release

    def test_reinstall_restores_a_missing_helper(self) -> None:
        release = self.reinstall_after(
            lambda release: (release / "bin/codex-exec-server").unlink()
        )

        self.assertTrue(os.access(release / "bin/codex-exec-server", os.X_OK))

    def test_reinstall_replaces_a_release_without_its_binaries(self) -> None:
        def damage(release: Path) -> None:
            shutil.rmtree(release / "bin")
            (release / "codex-path/rg").unlink()

        release = self.reinstall_after(damage)

        for name in ("bin/codex-code-mode-host", "codex-path/rg"):
            self.assertTrue(os.access(release / name, os.X_OK), name)

    def test_reinstall_replaces_a_corrupted_file(self) -> None:
        def damage(release: Path) -> None:
            (release / "bin/codex-code-mode-host").write_text("")
            (release / "licenses/NOTICE").write_text("")

        release = self.reinstall_after(damage)

        self.assertEqual(
            (release / "bin/codex-code-mode-host").read_text(), "#!/bin/sh\nexit 0\n"
        )
        self.assertEqual((release / "licenses/NOTICE").read_text(), "fixture notice\n")

    def test_reinstall_leaves_a_healthy_release_in_place(self) -> None:
        self.install_ok(LATEST)
        binary = self.release(LATEST) / "bin/codex"
        installed = binary.stat().st_ino
        # A file the archive never contained does not make the release damaged.
        (self.release(LATEST) / ".DS_Store").write_text("")

        self.install_ok(LATEST)

        self.assertEqual(binary.stat().st_ino, installed)
        self.assertEqual(self.leftovers(), [])

    def test_incomplete_archive_does_not_touch_the_install(self) -> None:
        self.install_ok(PREVIOUS)
        incomplete = {"omit": ("bin/codex-exec-server",)}

        for version in (PREVIOUS, LATEST):
            result = self.install(version, archive=self.archive(version, **incomplete))

            self.assertNotEqual(result.returncode, 0)
            self.assertIn("does not contain bin/codex-exec-server", result.stderr)
        self.assertEqual(self.selected(), self.release_name(PREVIOUS))
        self.assertTrue((self.release(PREVIOUS) / "bin/codex-exec-server").exists())
        self.assertFalse(self.release(LATEST).exists())
        self.assertEqual(self.leftovers(), [])

    def test_failed_repair_puts_the_release_back(self) -> None:
        self.install_ok(LATEST)
        release = self.release(LATEST)
        (release / "bin/codex-exec-server").unlink()
        # Fail the move that puts the verified copy in place, but not the one
        # that brings the displaced release back.
        self.write_executable(
            self.root / "mock/mv",
            f"""#!/bin/sh
for last; do :; done
case "$1" in
    */release) ;;
    *) [ "$last" != "{release}" ] || exit 1 ;;
esac
exec {shutil.which("mv")} "$@"
""",
        )
        path = f"{self.root / 'mock'}{os.pathsep}{os.environ['PATH']}"

        result = self.install(LATEST, env={"PATH": path})

        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(
            self.launch(self.bin_dir / "azel", cwd=self.root), f"azel {LATEST}\n"
        )
        self.assertEqual(self.leftovers(), [])


class RetentionTest(InstallerTestCase):
    def test_update_keeps_the_selected_and_the_replaced_release(self) -> None:
        for version in (OLDEST, PREVIOUS, LATEST):
            self.install_ok(version)

        self.assertEqual(
            self.releases(),
            [self.release_name(PREVIOUS), self.release_name(LATEST)],
        )
        self.assertEqual(
            (self.install_root / "previous-release").read_text(),
            f"{self.release_name(PREVIOUS)}\n",
        )

    def test_releases_installed_before_retention_are_pruned(self) -> None:
        for version in (OLDEST, PREVIOUS):
            self.plant(version)
        (self.install_root / "current").symlink_to(self.release(PREVIOUS))
        other_target = "riscv64-unknown-linux-musl"
        self.plant(OLDEST, target=other_target)

        self.install_ok(LATEST)

        self.assertEqual(
            self.releases(),
            [self.release_name(PREVIOUS), self.release_name(LATEST)],
        )

    def test_reinstall_keeps_the_replaced_release(self) -> None:
        for version in (OLDEST, PREVIOUS, LATEST, LATEST):
            self.install_ok(version)

        self.assertEqual(
            self.releases(),
            [self.release_name(PREVIOUS), self.release_name(LATEST)],
        )

    def test_replaced_release_recorded_as_a_path_is_kept(self) -> None:
        self.install_ok(LATEST)
        for version in (OLDEST, PREVIOUS):
            self.plant(version)
        # The first retention release stored the resolved directory.
        (self.install_root / "previous-release").write_text(
            f"{self.release(PREVIOUS).resolve()}\n"
        )

        self.install_ok(LATEST)

        self.assertEqual(
            self.releases(),
            [self.release_name(PREVIOUS), self.release_name(LATEST)],
        )

    def test_symlinked_releases_directory_keeps_the_replaced_release(self) -> None:
        storage = self.root / "storage"
        storage.mkdir()
        self.install_root.mkdir()
        (self.install_root / "releases").symlink_to(storage)

        for version in (OLDEST, PREVIOUS, LATEST):
            self.install_ok(version)

        self.assertEqual(
            self.releases(),
            [self.release_name(PREVIOUS), self.release_name(LATEST)],
        )

    def test_only_installer_made_directories_are_removed(self) -> None:
        releases = self.install_root / "releases"
        elsewhere = self.package(self.root / "elsewhere", OLDEST)
        self.package(releases / "development-build", OLDEST)
        self.package(releases / "notes", OLDEST)
        (releases / "notes/codex-package.json").unlink()
        (releases / self.release_name(OLDEST)).symlink_to(elsewhere)
        (releases / "README").write_text("kept\n")

        for version in (PREVIOUS, LATEST):
            self.install_ok(version)

        self.assertEqual(
            self.releases(),
            sorted(
                [
                    self.release_name(OLDEST),
                    self.release_name(PREVIOUS),
                    self.release_name(LATEST),
                    "README",
                    "development-build",
                    "notes",
                ]
            ),
        )
        self.assertTrue((elsewhere / "bin/codex").exists())

    def test_release_in_use_is_kept_until_it_is_idle(self) -> None:
        with self.in_use(self.plant(OLDEST)):
            self.install_ok(PREVIOUS)
            self.assertIn(self.release_name(OLDEST), self.releases())

        self.install_ok(PREVIOUS)

        self.assertEqual(self.releases(), [self.release_name(PREVIOUS)])

    @unittest.skipUnless(platform.system() == "Darwin", "Linux always has /proc")
    def test_release_is_kept_when_use_cannot_be_determined(self) -> None:
        self.plant(OLDEST)

        self.install_ok(PREVIOUS, env={"PATH": self.tools_without("lsof")})

        self.assertIn(self.release_name(OLDEST), self.releases())

    def test_failed_removal_does_not_fail_the_install(self) -> None:
        for version in (OLDEST, PREVIOUS):
            self.install_ok(version)
        self.write_executable(
            self.root / "mock/rm",
            f"""#!/bin/sh
for last; do :; done
case "$last" in
    */releases/.install.*) exit 1 ;;
esac
exec {shutil.which("rm")} "$@"
""",
        )
        path = f"{self.root / 'mock'}{os.pathsep}{os.environ['PATH']}"

        result = self.install(LATEST, env={"PATH": path})

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("could not remove every old release", result.stderr)
        self.assertEqual(
            self.launch(self.bin_dir / "azel", cwd=self.root), f"azel {LATEST}\n"
        )
        self.assertNotEqual(self.leftovers(), [])
        self.install_ok(LATEST)
        self.assertEqual(self.leftovers(), [])
        self.assertEqual(
            self.releases(),
            [self.release_name(PREVIOUS), self.release_name(LATEST)],
        )

    def test_abandoned_stage_is_cleared_by_the_next_install(self) -> None:
        abandoned = self.install_root / "releases/.install.abandoned"
        self.package(abandoned, OLDEST)

        self.install_ok(LATEST)

        self.assertEqual(self.releases(), [self.release_name(LATEST)])

    def test_daemon_packages_are_left_to_the_daemon(self) -> None:
        root = self.home / ".codex/packages/azel-daemon"

        for version in (OLDEST, PREVIOUS, LATEST):
            self.install_ok(version, env={"CODEX_INSTALL_DAEMON_ONLY": "1"})

        self.assertEqual(self.selected(root), self.release_name(LATEST))
        self.assertEqual(
            self.releases(root),
            [self.release_name(version) for version in (OLDEST, PREVIOUS, LATEST)],
        )
        self.assertFalse((root / "previous-release").exists())
        self.assertFalse(self.install_root.exists())


class ActivationTest(InstallerTestCase):
    @unittest.skipUnless(platform.system() == "Darwin", "only macOS uses mv -h")
    def test_gnu_mv_ahead_of_the_system_mv_still_activates(self) -> None:
        # GNU mv, as Homebrew's coreutils installs it, rejects the BSD -h flag.
        self.write_executable(
            self.root / "mock/mv",
            """#!/bin/sh
case "${1:-}" in
    -*h*)
        echo "mv: invalid option -- 'h'" >&2
        exit 1
        ;;
esac
exec /bin/mv "$@"
""",
        )
        path = f"{self.root / 'mock'}{os.pathsep}{os.environ['PATH']}"

        for version in (PREVIOUS, LATEST):
            self.install_ok(version, env={"PATH": path})

        self.assertEqual(self.selected(), self.release_name(LATEST))
        self.assertEqual(list(self.release(PREVIOUS).glob(".current.*")), [])


class LockTest(InstallerTestCase):
    """Covers installers that overlap, are interrupted, or find a stale lock."""

    def setUp(self) -> None:
        super().setUp()
        self.lock = self.install_root / "install.lock.d"
        # Without flock and lockf the installer shares a directory lock with
        # the daemon.
        self.directory_lock = {"PATH": self.tools_without("flock", "lockf")}

    def owners(self) -> list[Path]:
        """Returns the metadata directories of installers at the lock."""
        return sorted(self.install_root.glob(".install-lock.*"))

    def daemon_is_locked_out(self) -> bool:
        """Reports whether the daemon's own lock call would have to wait."""
        # The daemon locks the same file with lockf on macOS and flock on Linux.
        lock = fcntl.lockf if platform.system() == "Darwin" else fcntl.flock
        with (self.install_root / "install.lock").open("a") as file:
            try:
                lock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return True
            lock(file, fcntl.LOCK_UN)
            return False

    def older_lockf(self) -> str:
        """Returns a PATH whose lockf cannot lock an open descriptor."""
        self.write_executable(
            self.root / "mock/lockf",
            """#!/bin/sh
if [ "$#" -lt 2 ]; then
    echo "usage: lockf [-kns] [-t seconds] file command [arguments]" >&2
    exit 64
fi
exec /usr/bin/lockf "$@"
""",
        )
        return str(self.root / "mock")

    def abandon_lock(self, *, pid: int, process_start: Optional[str]) -> None:
        """Leaves a lock that `pid` appears to have held for twenty minutes."""
        owner = self.install_root / ".install-lock.abcdef"
        owner.mkdir(parents=True)
        (owner / "pid").write_text(f"{pid}\n")
        (owner / "started_at").write_text(f"{int(time.time()) - TEN_MINUTE_GRACE}\n")
        if process_start is not None:
            (owner / "process_start").write_text(f"{process_start}\n")
        self.lock.symlink_to(owner)
        self.expire_lock()

    def expire_lock(self) -> None:
        """Ages the lock past the ten minutes after which it may be reclaimed."""
        expired = time.time() - TEN_MINUTE_GRACE
        os.utime(self.lock, (expired, expired), follow_symlinks=False)

    def assert_overlapping_install_waits(self, env: dict[str, str]) -> None:
        holder, hold = self.start_held_install(PREVIOUS, env=env)
        waiter = self.start_install(LATEST, env=env)

        time.sleep(2)

        self.assertIsNone(waiter.poll())
        self.assertFalse((self.install_root / "current").exists())
        hold.unlink()
        self.finish(holder)
        self.finish(waiter)
        self.assertEqual(self.selected(), self.release_name(LATEST))
        self.assertEqual(self.leftovers(), [])

    def assert_interrupted_install_cleans_up(self, env: dict[str, str]) -> None:
        self.install_ok(PREVIOUS, env=env)
        process, _ = self.start_held_install(LATEST, env=env)

        # A terminal and the daemon both signal the installer's whole group.
        os.killpg(process.pid, signal.SIGTERM)

        process.communicate(timeout=60)
        self.assertNotEqual(process.returncode, 0)
        self.assertEqual(self.selected(), self.release_name(PREVIOUS))
        self.assertEqual(self.releases(), [self.release_name(PREVIOUS)])
        self.assertEqual(self.leftovers(), [])
        self.assertEqual(list(self.temporary.iterdir()), [])
        self.install_ok(LATEST, env=env)

    def assert_concurrent_installs_succeed(self, env: dict[str, str]) -> None:
        versions = (OLDEST, PREVIOUS, LATEST, LATEST)

        for process in [self.start_install(version, env=env) for version in versions]:
            self.finish(process)

        self.assertIn(self.selected(), map(self.release_name, versions))
        self.assertEqual(
            self.launch(self.bin_dir / "azel", cwd=self.root),
            f"azel {self.selected().removesuffix('-' + self.target)}\n",
        )
        self.assertEqual(self.leftovers(), [])

    def test_overlapping_install_waits_for_the_file_lock(self) -> None:
        self.assert_overlapping_install_waits({})

    def test_file_lock_holds_off_the_daemon(self) -> None:
        process, hold = self.start_held_install(LATEST)

        self.assertTrue(self.daemon_is_locked_out())
        hold.unlink()
        self.finish(process)
        self.assertFalse(self.daemon_is_locked_out())

    @unittest.skipUnless(platform.system() == "Darwin", "lockf is the macOS tool")
    def test_older_lockf_still_takes_the_file_lock(self) -> None:
        path = f"{self.older_lockf()}{os.pathsep}{os.environ['PATH']}"
        self.assert_overlapping_install_waits({"PATH": path})
        process, hold = self.start_held_install(LATEST, env={"PATH": path})

        self.assertTrue(self.daemon_is_locked_out())
        self.assertFalse(self.lock.exists())
        hold.unlink()
        self.finish(process)

    @unittest.skipUnless(platform.system() == "Darwin", "lockf is the macOS tool")
    def test_older_lockf_without_perl_uses_the_directory_lock(self) -> None:
        path = f"{self.older_lockf()}{os.pathsep}{self.tools_without('perl')}"
        process, hold = self.start_held_install(LATEST, env={"PATH": path})

        self.assertTrue(self.lock.is_symlink())
        hold.unlink()
        self.finish(process)
        self.assertEqual(self.leftovers(), [])

    def test_overlapping_install_waits_for_the_directory_lock(self) -> None:
        self.assert_overlapping_install_waits(self.directory_lock)

    def test_interrupted_install_cleans_up_under_the_file_lock(self) -> None:
        self.assert_interrupted_install_cleans_up({})

    def test_interrupted_install_cleans_up_under_the_directory_lock(self) -> None:
        self.assert_interrupted_install_cleans_up(self.directory_lock)

    def test_concurrent_installs_succeed_with_the_file_lock(self) -> None:
        self.assert_concurrent_installs_succeed({})

    def test_concurrent_installs_succeed_with_the_directory_lock(self) -> None:
        self.assert_concurrent_installs_succeed(self.directory_lock)

    def test_directory_lock_names_the_installer_for_the_daemon(self) -> None:
        self.install_root = self.home / ".codex/packages/azel-daemon"
        self.lock = self.install_root / "install.lock.d"
        daemon = self.directory_lock | {"CODEX_INSTALL_DAEMON_ONLY": "1"}

        process, hold = self.start_held_install(LATEST, env=daemon)

        self.assertTrue(self.lock.is_symlink())
        self.assertEqual((self.lock / "pid").read_text(), f"{process.pid}\n")
        self.assertTrue((self.lock / "started_at").read_text().strip().isdigit())
        hold.unlink()
        self.finish(process)
        self.assertEqual(self.selected(), self.release_name(LATEST))
        self.assertEqual(self.leftovers(), [])

    def test_killed_installer_lock_is_reclaimed_once_it_expires(self) -> None:
        killed, _ = self.start_held_install(PREVIOUS, env=self.directory_lock)
        os.killpg(killed.pid, signal.SIGKILL)
        killed.communicate()
        self.assertNotEqual(self.leftovers(), [])
        process = self.start_install(LATEST, env=self.directory_lock)
        self.wait_until(lambda: len(self.owners()) == 2, process)

        # The daemon and earlier installers give a lock ten minutes of grace.
        time.sleep(2)
        self.assertIsNone(process.poll())
        self.expire_lock()

        self.finish(process)
        self.assertEqual(self.selected(), self.release_name(LATEST))
        self.assertEqual(self.leftovers(), [])

    def test_lock_left_without_an_owner_is_reclaimed(self) -> None:
        # Earlier installers created the directory before writing its owner.
        self.lock.mkdir(parents=True)
        self.expire_lock()

        self.install_ok(LATEST, env=self.directory_lock)

        self.assertEqual(self.leftovers(), [])

    def test_expired_lock_with_a_recycled_pid_is_reclaimed(self) -> None:
        self.abandon_lock(pid=os.getpid(), process_start="another process")

        self.install_ok(LATEST, env=self.directory_lock)

        self.assertEqual(self.leftovers(), [])

    def test_reclaiming_a_daemon_lock_cleans_up_its_private_directory(self) -> None:
        self.abandon_lock(pid=os.getpid(), process_start="a former owner")
        owner = self.lock.resolve().rename(self.install_root / "install-lock-abcdef")
        self.lock.unlink()
        self.lock.symlink_to(owner)
        self.expire_lock()

        self.install_ok(LATEST, env=self.directory_lock)

        self.assertFalse(owner.exists())
        self.assertEqual(self.leftovers(), [])

    def test_expired_lock_of_a_live_installer_is_kept(self) -> None:
        holder, hold = self.start_held_install(PREVIOUS, env=self.directory_lock)
        self.expire_lock()
        waiter = self.start_install(LATEST, env=self.directory_lock)
        self.wait_until(lambda: len(self.owners()) == 2, waiter)

        time.sleep(2)

        self.assertIsNone(waiter.poll())
        self.assertEqual((self.lock / "pid").read_text(), f"{holder.pid}\n")
        hold.unlink()
        self.finish(holder)
        self.finish(waiter)
        self.assertEqual(self.selected(), self.release_name(LATEST))
        self.assertEqual(self.leftovers(), [])

    def test_expired_lock_of_a_live_daemon_is_kept(self) -> None:
        # The daemon records no start time, so its live PID must be trusted.
        self.abandon_lock(pid=os.getpid(), process_start=None)
        waiter = self.start_install(LATEST, env=self.directory_lock)
        self.wait_until(lambda: len(self.owners()) == 2, waiter)

        time.sleep(2)

        self.assertIsNone(waiter.poll())
        self.assertTrue(self.lock.is_symlink())
        self.lock.unlink()
        self.finish(waiter)
        self.assertEqual(self.selected(), self.release_name(LATEST))

    def test_installers_reclaiming_one_stale_lock_all_succeed(self) -> None:
        self.abandon_lock(pid=os.getpid(), process_start="another process")
        versions = (OLDEST, PREVIOUS, LATEST)

        for process in [
            self.start_install(version, env=self.directory_lock) for version in versions
        ]:
            self.finish(process)

        self.assertIn(self.selected(), map(self.release_name, versions))
        self.assertEqual(self.leftovers(), [])


if __name__ == "__main__":
    unittest.main()
