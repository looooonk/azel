# Contributing to Azel

Thanks for taking the time to improve Azel. Bug reports, feature ideas,
documentation fixes, design feedback, and focused code contributions are all
welcome.

## Before you start

- Search the [issue tracker](https://github.com/looooonk/azel/issues)
  before opening a new report.
- Use the issue forms for bugs and feature proposals. Clear reproduction steps,
  terminal details, screenshots, and relevant logs make reports much easier to
  act on.
- Open an issue before starting a large change or a new feature. Early alignment
  helps avoid duplicated work and keeps the implementation consistent with the
  TUI architecture.
- Small documentation fixes and narrowly scoped corrections can go directly to
  a pull request.

## Development setup

Azel is a Rust workspace. Install Rust through
[rustup](https://rustup.rs/), clone the repository, and install the workspace
helpers:

```sh
git clone https://github.com/looooonk/azel.git
cd azel
cargo install --locked just
cargo install --locked dotslash
cargo install --locked cargo-nextest
```

See [docs/install.md](docs/install.md) for platform dependencies and a complete
source-build walkthrough.

### Native macOS app

The Swift package in `apps/macos` implements the desktop client. On macOS,
run its tests and build the standalone bundle from the repository root.

```sh
python3 scripts/macos/prepare_fonts.py
swift test --package-path apps/macos
python3 scripts/build_macos_app.py --app-only
python3 scripts/macos/smoke.py dist/macos/Azel.app
open dist/macos/Azel.app
```

The app bundles Open Sans as its default typeface. Font preparation downloads the
optional Satoshi conversation typeface for local SwiftPM and Xcode builds.
The standalone build runs this step automatically and includes both families and
their licenses for offline use. [Satoshi on Fontshare](https://www.fontshare.com/fonts/satoshi)

The build compiles the Swift executable and private Rust services, verifies
the pinned ripgrep download, and signs the bundle locally. Omit `--app-only`
to create a DMG. For Swift-only changes after building once, pass
`--runtime-dir codex-rs/target/dev-small` to reuse the compiled Rust helpers.

For faster UI iteration, launch the unbundled Debug executable after the
first build. The absolute path must contain `codex`, `azel-desktop-server`,
`codex-code-mode-host`, and `codex-exec-server`.

```sh
AZEL_DESKTOP_HELPERS="$PWD/codex-rs/target/dev-small" swift run --package-path apps/macos AzelMac
```

In Xcode, open `apps/macos/Package.swift`, select the **AzelMac** scheme,
and set `AZEL_DESKTOP_HELPERS` to that same absolute path under **Edit Scheme
→ Run → Arguments → Environment Variables**. This override applies to unbundled
Debug runs. Release apps launch the signed helpers inside their own bundle.

The Codex and Claude integrations run over separate stdio pipes. Test bridge
changes with `just test --cargo-profile dev-small -p azel-desktop-server`.

## Making a change

1. Create a focused branch from the latest `main`.
2. Keep backend logic separate from TUI presentation concerns.
3. Add or update tests for behavior changes. User-visible TUI changes require
   matching `insta` snapshot coverage.
4. Update user-facing documentation when behavior changes.
5. Keep unrelated cleanups in separate pull requests.

Follow the repository conventions in [AGENTS.md](AGENTS.md), including the Rust
and TUI-specific guidance. The [repository guide](docs/repository-guide.md)
maps the main directories, ownership boundaries, generated files, and common
validation commands.

## Validate your work

Run the tests for the crate you changed, then apply lint fixes and formatting.
For example, a TUI change should finish with:

```sh
just test --cargo-profile dev-small -p codex-tui
just fix --profile dev-small -p codex-tui
just fmt
```

If you intentionally changed TUI output, review every pending snapshot before
accepting it. Changes to shared crates may need the complete test suite; call
that out in the pull request if you could not run it locally.

The complete workspace suite also builds the native voice helper. It requires
GStreamer 1.28 or newer, its development libraries, and the base/good plugins.
On macOS, `brew install gstreamer` provides these dependencies.
For workspace-wide runs, match the V8 probe's expectation to the sandbox feature
required by Code Mode:

```sh
just test --workspace --features codex-v8-poc/sandbox --cargo-profile dev-small
```

## Updating the Codex backend

The `upstream` remote is [openai/codex](https://github.com/openai/codex). Merge
it into `main` while keeping the agent harness unchanged. Adapt native session,
execution, and protocol APIs at the TUI and client boundaries, and keep
presentation features in `codex-rs/tui`. Prefer reusing upstream parsers and
renderers with small adapters for the full-screen workspace.

Name the imported upstream revision in the merge commit message. Update the
backend and model-catalog compatibility constants in
`codex-rs/build-info/src/lib.rs` in the same change.
Those constants are independent of Azel's release version. Preserve the
legacy rollout and queue migration tests: imported work must retain its identity,
and uncertain or paused inputs must not start automatically. Regenerate the Cargo,
Bazel, configuration, and protocol fixtures when their inputs change.

## Supporting a new Claude Code version

Claude Code ships as a closed-source binary, so there is no upstream to merge.
Azel drives the unmodified `claude` binary and records the versions it has been
tested against. To support a newer release, install it, run the live
compatibility tests against it, refresh the recorded protocol fixtures if its
output changed, and then raise the tested version. See
[Claude Code in Azel](docs/claude-code.md) for the exact steps.

## Open a pull request

Keep the title concise and complete the pull request template. A useful pull
request explains:

- what changed and why;
- the issue or user need it addresses;
- how the result was tested;
- any limitations, follow-up work, or platform-specific behavior;
- screenshots for visible TUI changes.

Reviews may ask for changes to scope, architecture, tests, or user experience.
That feedback is part of keeping a large, fast-moving Rust codebase maintainable.

## Community expectations

Be respectful, patient, and constructive. Assume good intent, criticize ideas
rather than people, and make room for contributors with different backgrounds
and levels of experience. Harassment, discrimination, and personal attacks are
not acceptable in project spaces.

Contributions submitted to this repository are licensed under the project's
[Apache-2.0 license](LICENSE).
