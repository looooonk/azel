#!/usr/bin/env python3
"""Regression tests for how scripts/install.sh lays out and maintains an install.

Every test installs fixture archives into its own temporary home, so nothing
outside that directory is read or changed.
"""

import json
import os
import platform
import shutil
import subprocess
import tarfile
import tempfile
import unittest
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

    def archive(self, version: str, *, omit: tuple[str, ...] = ()) -> Path:
        """Builds a release archive for `version` without the `omit` files."""
        self.archives += 1
        directory = self.root / "archives" / str(self.archives)
        package = directory / "azel-package"
        for name in EXECUTABLES:
            if name in omit:
                continue
            path = package / name
            path.parent.mkdir(parents=True, exist_ok=True)
            contents = "#!/bin/sh\nexit 0\n"
            if name == "bin/codex":
                contents = f"#!/bin/sh\nprintf 'azel {version}\\n'\n"
            path.write_text(contents)
            path.chmod(0o755)
        manifest = {"name": "azel", "target": self.target, "version": version}
        (package / "codex-package.json").write_text(
            json.dumps(manifest, indent=2, sort_keys=True) + "\n"
        )
        archive = directory / f"azel-package-{self.target}.tar.gz"
        with tarfile.open(archive, "w:gz") as output:
            output.add(package, arcname=package.name)
        return archive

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


if __name__ == "__main__":
    unittest.main()
