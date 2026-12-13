#!/usr/bin/env python3
"""Exercise the bundle's private runtimes with empty stores and a stock Finder PATH."""

import argparse
import asyncio
import json
import os
import plistlib
import re
import subprocess
import tempfile
import time
from pathlib import Path


async def check_service(command, env, query):
    server = await asyncio.create_subprocess_exec(
        *command,
        stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE,
        cwd=env["HOME"],
        env=env,
    )

    async def send(message):
        server.stdin.write(json.dumps(message).encode() + b"\n")
        await server.stdin.drain()

    async def request(number, method, params):
        await send({"id": number, "method": method, "params": params})
        while line := await server.stdout.readline():
            message = json.loads(line)
            if message.get("id") == number and "method" not in message:
                if "error" in message:
                    raise RuntimeError(f"{method}: {message['error']}")
                return message["result"]
        raise RuntimeError(f"{command[0]} exited during {method}")

    try:
        async with asyncio.timeout(60):
            await request(
                1, "initialize", {"clientInfo": {"name": "azel_smoke", "version": "1"}}
            )
            await send({"method": "initialized"})
            result = await request(2, query, {})
            if not isinstance(result.get("data"), list):
                raise TypeError(f"Invalid {query} response")
    finally:
        server.stdin.close()
        try:
            await asyncio.wait_for(server.wait(), timeout=5)
        except TimeoutError:
            server.kill()
            await server.wait()


def launch_app(gui, helpers, env):
    expected = {helpers / "codex", helpers / "azel-desktop-server"}
    with subprocess.Popen([gui], cwd=env["HOME"], env=env) as app:
        try:
            deadline = time.monotonic() + 45
            while app.poll() is None and time.monotonic() < deadline:
                children = subprocess.run(
                    ["pgrep", "-P", str(app.pid)],
                    check=False,
                    text=True,
                    capture_output=True,
                ).stdout.split()
                if children:
                    commands = subprocess.run(
                        ["ps", "-p", ",".join(children), "-o", "comm="],
                        check=False,
                        text=True,
                        capture_output=True,
                    ).stdout.splitlines()
                    if expected.issubset(
                        Path(cmd.strip()).resolve() for cmd in commands
                    ):
                        print("The desktop window launched both bundled services.")
                        return
                time.sleep(0.25)
            raise RuntimeError("Desktop startup failed to launch both bundled services")
        finally:
            if app.poll() is None:
                app.terminate()
                try:
                    app.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    app.kill()


def main(app, launch):
    contents = app.resolve() / "Contents"
    helpers = contents / "Helpers"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    gui = contents / "MacOS" / info["CFBundleExecutable"]
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
    resources = contents / "Resources"
    for bundle, files in {
        "AzelMac_AzelMac": [
            f"{family}/{family}-{style}.ttf"
            for family in ("Geist", "OpenSans", "Satoshi")
            for style in ("Variable", "VariableItalic")
        ]
        # The app force-unwraps these images when their views first draw.
        + [
            f"{icon}.png"
            for icon in (
                "OpenAI",
                "Claude",
                "Gemini",
                "Bolt",
                "BoltFilled",
                "AskApproval",
                "AutoApproval",
                "FullAccess",
            )
        ],
        "SwiftMath_SwiftMath": [
            "mathFonts.bundle/latinmodern-math.otf",
            "mathFonts.bundle/latinmodern-math.plist",
        ],
        "Highlightr_Highlightr": [
            "highlight.min.js",
            "atom-one-dark.min.css",
            "xcode.min.css",
        ],
    }.items():
        for name in files:
            resource = resources / f"{bundle}.bundle/Contents/Resources" / name
            if not resource.is_file() or resource.stat().st_size == 0:
                raise ValueError(f"Missing desktop resource: {resource}")
    for binary in [gui, *helpers.iterdir()]:
        linked = subprocess.check_output(["otool", "-L", binary], text=True)
        # Universal binaries, which Swift Build emits on Xcode 26, repeat an
        # unindented header per architecture. Only indented lines name libraries.
        for line in linked.splitlines():
            if not line[:1].isspace():
                continue
            path = line.strip().partition(" (compatibility version")[0]
            if not path.startswith(
                ("/System/Library/", "/usr/lib/", "@rpath/libswift")
            ):
                raise ValueError(f"{binary.name} requires external library {path}")
        version = subprocess.check_output(["vtool", "-show-build", binary], text=True)
        # Check every architecture of a universal binary, not just the first.
        minimums = re.findall(r"\bminos (\d+)\.(\d+)", version) or re.findall(
            r"LC_VERSION_MIN_MACOSX\s+cmdsize \d+\s+version (\d+)\.(\d+)", version
        )
        if not minimums or max(tuple(map(int, m)) for m in minimums) > (14, 0):
            found = ", ".join(".".join(m) for m in minimums) or "no version"
            raise ValueError(
                f"{binary.name} targets macOS {found}; Azel supports macOS 14.0"
            )

    with tempfile.TemporaryDirectory(prefix="azel-app-smoke-") as directory:
        home = Path(directory)
        codex_home = home / ".codex"
        codex_home.mkdir()
        env = {
            "HOME": directory,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": directory,
            "CODEX_HOME": str(codex_home),
            "AZEL_HOME": str(home / ".azel"),
            "CLAUDE_CONFIG_DIR": str(home / ".claude"),
        }
        if launch:
            launch_app(gui, helpers, env)
        subprocess.run([helpers / "rg", "--version"], check=True, env=env)
        subprocess.run(
            [helpers / "codex-exec-server", "--help"],
            check=True,
            env=env,
            stdout=subprocess.DEVNULL,
        )
        asyncio.run(
            check_service([helpers / "azel-desktop-server"], env, "project/list")
        )
        codex_env = {**env, "PATH": str(helpers) + os.pathsep + env["PATH"]}
        asyncio.run(
            check_service(
                [helpers / "codex", "app-server", "--stdio"], codex_env, "thread/list"
            )
        )
    print("Bundled Codex and desktop services initialized and listed records.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument(
        "--launch", action="store_true", help="Also launch and close the GUI"
    )
    args = parser.parse_args()
    main(args.app, args.launch)
