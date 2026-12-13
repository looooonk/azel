#!/usr/bin/env python3
"""Build a standalone Azel.app and drag-to-Applications disk image on macOS."""

import argparse
import json
import os
import platform
import plistlib
import shutil
import subprocess
import sys
import tempfile
import tomllib
from pathlib import Path

from build_release_package import file_sha256, read_ripgrep_release
from macos.prepare_fonts import prepare_fonts
from rusty_v8 import prepare

ROOT = Path(__file__).resolve().parents[1]
MAC = ROOT / "apps/macos"
SCRIPTS = ROOT / "scripts/macos"
CODEX = ("codex", "codex-code-mode-host", "codex-exec-server")
BRIDGE = "azel-desktop-server"


def build_rust(binaries, profile):
    command = [
        "cargo",
        "build",
        "--locked",
        "--profile",
        profile,
        "--message-format=json-render-diagnostics",
    ]
    packages = {
        "codex": "codex-cli",
        "codex-exec-server": "codex-exec-server-cli",
        "codex-code-mode-host": "codex-code-mode-host",
        BRIDGE: BRIDGE,
    }
    for binary in binaries:
        command.extend(["-p", packages[binary], "--bin", binary])
    environment = dict(os.environ)
    if "codex-code-mode-host" in binaries:
        environment.update(prepare(command))
    outputs = {}
    with subprocess.Popen(
        command,
        cwd=ROOT / "codex-rs",
        env=environment,
        stdout=subprocess.PIPE,
        text=True,
    ) as cargo:
        for line in cargo.stdout:
            event = json.loads(line)
            if event["reason"] == "compiler-artifact" and event.get("executable"):
                outputs[event["target"]["name"]] = Path(event["executable"])
        if status := cargo.wait():
            raise subprocess.CalledProcessError(status, command)
    return {name: outputs[name] for name in binaries}


def stage_app(app, args, version, arch):
    gui = app / "Contents/MacOS"
    helpers = app / "Contents/Helpers"
    resources = app / "Contents/Resources"
    licenses = resources / "Licenses/ripgrep"
    for directory in (gui, helpers, licenses):
        directory.mkdir(parents=True)

    prepare_fonts()
    info = plistlib.loads((MAC / "Distribution/Info.plist").read_bytes())
    # Swift Build resolves Bundle.module from Contents/Resources in a standalone app.
    # An explicit triple pins the GUI to the app's minimum macOS; without one, Xcode 26's
    # Swift Build links it at the build host's version. Xcode 26 still links it universal.
    swift = [
        "swift",
        "build",
        "--build-system",
        "swiftbuild",
        "--package-path",
        str(MAC),
        "-c",
        "release",
        "--triple",
        f"{arch}-apple-macosx{info['LSMinimumSystemVersion']}",
    ]
    subprocess.run([*swift, "--product", "AzelMac"], check=True)
    swift_output = Path(
        subprocess.check_output([*swift, "--show-bin-path"], text=True).strip()
    )
    for bundle in (
        "AzelMac_AzelMac.bundle",
        "SwiftMath_SwiftMath.bundle",
        "Highlightr_Highlightr.bundle",
    ):
        shutil.copytree(swift_output / bundle, resources / bundle)
    checkouts = MAC / ".build/checkouts"
    for package, notices in {
        "MarkdownView": ["LICENSE"],
        "RichText": ["LICENSE"],
        "SwiftMath": ["LICENSE"],
        "Highlightr": ["LICENSE", "src/assets/highlighter/LICENSE"],
        "swift-markdown": ["LICENSE.txt", "NOTICE.txt"],
        "swift-cmark": ["COPYING"],
    }.items():
        for notice in notices:
            dest = resources / "Licenses" / package / notice
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(checkouts / package / notice, dest)
    shutil.copyfile(swift_output / "AzelMac", gui / "AzelMac")
    (gui / "AzelMac").chmod(0o755)

    if args.cli_package:
        binaries = {name: args.cli_package / "bin" / name for name in CODEX}
        binaries.update(build_rust((BRIDGE,), args.profile))
        binaries["rg"] = args.cli_package / "codex-path/rg"
        shutil.copytree(
            args.cli_package / "licenses/ripgrep", licenses, dirs_exist_ok=True
        )
    else:
        if args.runtime_dir:
            binaries = {name: args.runtime_dir / name for name in (*CODEX, BRIDGE)}
        else:
            binaries = build_rust((*CODEX, BRIDGE), args.profile)
        target = "aarch64-apple-darwin" if arch == "arm64" else "x86_64-apple-darwin"
        rg, notices = read_ripgrep_release(target)
        (helpers / "rg").write_bytes(rg)
        (helpers / "rg").chmod(0o755)
        for name, contents in notices.items():
            (licenses / name).write_bytes(contents)

    for name, source in binaries.items():
        dest = helpers / name
        shutil.copyfile(source, dest)
        dest.chmod(0o755)
        # dev-small binaries contain local symbols. Strip the private copy only.
        if name != "rg":
            subprocess.run(["strip", "-S", "-x", dest], check=True)

    for binary in [gui / "AzelMac", *helpers.iterdir()]:
        # Older lipo releases read every argument after -verify_arch as an architecture.
        subprocess.run(["lipo", binary, "-verify_arch", arch], check=True)
    for name in ("LICENSE", "NOTICE"):
        shutil.copyfile(ROOT / name, resources / "Licenses" / name)

    shutil.copyfile(MAC / "Distribution/Azel.icns", resources / "Azel.icns")
    info["CFBundleShortVersionString"] = version.split("-")[0].split("+")[0]
    info["CFBundleVersion"] = str(args.build_number)
    info["AzelReleaseVersion"] = version
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
    subprocess.run([SCRIPTS / "sign-app.sh", app, "-"], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "dist/macos")
    parser.add_argument(
        "--profile", choices=["dev-small", "release"], default="dev-small"
    )
    parser.add_argument("--build-number", type=int, default=1)
    parser.add_argument(
        "--app-only", action="store_true", help="Skip disk image creation"
    )
    runtime = parser.add_mutually_exclusive_group()
    runtime.add_argument(
        "--runtime-dir", type=Path, help="Use four prebuilt Rust helpers"
    )
    runtime.add_argument(
        "--cli-package", type=Path, help="Use an extracted, verified CLI release"
    )
    args = parser.parse_args()
    arch = platform.machine()
    if sys.platform != "darwin" or arch not in ("arm64", "x86_64"):
        parser.error("build on an Apple Silicon or Intel Mac")
    if args.build_number < 1:
        parser.error("build number must be positive")

    version = tomllib.loads((ROOT / "codex-rs/Cargo.toml").read_text())["workspace"][
        "package"
    ]["version"]
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".build-", dir=output) as temporary:
        stage = Path(temporary)
        app = stage / "Azel.app"
        stage_app(app, args, version, arch)
        if not args.app_only:
            dmg = stage / f"Azel-{version}-macOS-{arch}.dmg"
            subprocess.run([SCRIPTS / "make-dmg.sh", app, dmg], check=True)
            checksum = dmg.with_suffix(".dmg.sha256")
            checksum.write_text(f"{file_sha256(dmg)}  {dmg.name}\n")
            for asset in (dmg, checksum):
                asset.replace(output / asset.name)
        previous = output / app.name
        if previous.exists():
            previous.rename(stage / "previous.app")
        app.rename(previous)
    print(output / "Azel.app")


if __name__ == "__main__":
    main()
