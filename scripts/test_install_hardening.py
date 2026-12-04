#!/usr/bin/env python3
"""Regression tests for how scripts/install.sh lays out and maintains an install.

Every test installs fixture archives into its own temporary home, so nothing
outside that directory is read or changed.
"""

import contextlib
import json
import os
import platform
import shutil
import subprocess
import tarfile
import tempfile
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
                contents = f"#!/bin/sh\nprintf 'azel {version}\\n'\n"
            self.write_executable(package / name, contents)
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
        tools = self.root / "tools"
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
        release = self.reinstall_after(
            lambda release: (release / "bin/codex-code-mode-host").write_text("")
        )

        self.assertEqual(
            (release / "bin/codex-code-mode-host").read_text(), "#!/bin/sh\nexit 0\n"
        )

    def test_reinstall_leaves_a_healthy_release_in_place(self) -> None:
        self.install_ok(LATEST)
        binary = self.release(LATEST) / "bin/codex"
        installed = binary.stat().st_ino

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


if __name__ == "__main__":
    unittest.main()
