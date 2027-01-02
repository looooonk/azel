# Repository guide

The terminal and native macOS clients both run Codex, Claude Code and
Antigravity sessions. Codex runs from the Rust workspace. Azel connects to
the separately installed `claude` and `agy` binaries through bridges that
translate each harness's protocol into app-server types.

## Directory map

| Path                              | Responsibility                                                                        |
| --------------------------------- | ------------------------------------------------------------------------------------- |
| `codex-rs/tui`                    | Full-screen dashboard, session workspace, views, input, and TUI orchestration         |
| `apps/macos/Sources/AzelMac`      | Native SwiftUI and AppKit views, desktop state, and runtime clients                   |
| `codex-rs/desktop-server`         | Desktop JSON-RPC service for bridged harnesses and the project catalog                 |
| `codex-rs/claude-code`            | Claude Code binary, stream-json protocol, and stored sessions                          |
| `codex-rs/antigravity`            | Antigravity binary and Agent Client Protocol (ACP) client                             |
| `codex-rs/claude-bridge`, `codex-rs/antigravity-bridge` | Harness sessions, queues, approvals, and translation into app-server events |
| `codex-rs/azel-projects`          | Project catalog, persisted session keys, and project colors                            |
| `codex-rs/azel-titles`            | Language selection for automatic chat titles                                           |
| `codex-rs/cli`                    | Command-line entry point and dispatch into the TUI, exec mode, servers, and utilities |
| `codex-rs/core`                   | Retained Codex agent runtime; avoid expanding it when a focused crate can own new behavior |
| `codex-rs/app-server*`            | Public app-server protocol, transports, clients, daemon, and server implementation    |
| `codex-rs/exec-server*`           | Connected execution-server protocol and implementation                                |
| `codex-rs/protocol`               | Shared conversation and session protocol types                                        |
| `sdk`                             | Retained Python and TypeScript integration surfaces                                   |
| `scripts`                         | Local formatting, packaging, installation, and development helpers                    |
| `.github`                         | Azel issue forms, CI, release automation, and compatibility checks                    |
| `bazel`, `patches`, `third_party` | Cross-platform builds and vendored dependency support                                 |

Most Rust crates have narrower ownership than this table can show. Read the
nearest module and crate documentation before choosing a destination. Prefer a
small public API and private implementation modules over adding convenience
code to a central crate.

## Ownership and upstreams

Azel owns the macOS app, `codex-rs/tui`, every `azel-*` crate, and the modules
this fork added to upstream crates. Everything else under `codex-rs` comes from
[openai/codex](https://github.com/openai/codex), which is the `upstream` remote.
Merge upstream into `main` to pick up backend changes, and keep Azel's edits to
upstream-owned files small so those merges stay cheap.

Azel tracks compatibility with [Claude Code](claude-code.md) and
[Antigravity](antigravity.md) independently of the Codex upstream.

## Following a request

### Terminal

Start in [`tui/src/app_shell`](../codex-rs/tui/src/app_shell). The runtime
multiplexes terminal events, backend events and timers. `input_router.rs`
decides which control consumes a key before the composer or dashboard acts.

For a backend operation, start with the relevant trait in `backend/` and its
direct Codex implementation. The matching module in `harness_backend/` routes
requests to the harness that owns the thread. `recording_backend/` implements
the same contracts for shell tests. A component that only lists sessions
can depend on `SessionBackend` alone.

For missing sessions, check `harness_backend/thread_lookup.rs` for provider
selection and timeouts, then `thread_list.rs` for page boundaries. For stale
data after switching chats, check `session_hydration/` for the background
lookup, catalog reconciliation and checks before applying the result.

### macOS

The [desktop runtime](../apps/macos/Sources/AzelMac/Runtime) talks to Codex
through the app-server and to each bridge through a separate desktop server.
`Transport/` preserves the order of packets arriving over each pipe.
`Events/` dispatches notifications and server requests. `Conversation/` owns
thread state, prompt matching, history reads and subscription lifetime.
Opening a chat can read its history without taking writer ownership.

In the [desktop server](../codex-rs/desktop-server/src), `transport.rs` owns
stdio. `rpc.rs` separates requests from notifications and approval replies.
`params.rs` decodes request fields and `queue.rs` implements the shared
steering and queue operations. Each bridge translates the resulting events
for both clients.

## Naming boundaries

Published archives install an `azel` launcher. The Cargo workspace and
several internal binaries and crate names still use `codex` for compatibility
with the retained backend. Do not mechanically rename internal identifiers or
document `codex` as the user-facing executable unless a command is explicitly
for development. New Azel-owned crates use the `azel-` prefix.

The Python and TypeScript packages retain their published OpenAI package names.
They are compatibility surfaces, not the primary Azel distribution.

## Choosing where a change belongs

- Keep presentation, focus, key handling and view state in the client that uses them.
- Put reusable behavior in the narrowest existing backend crate that owns the
  concept. Introduce a focused crate before defaulting to `codex-rs/core`.
- Keep binary and wire protocol details in the corresponding harness crate.
  Put the mapping to app-server threads, turns and items in its bridge.
- Make new app-server API changes in v2 and update its public documentation and
  generated fixtures in the same change.
- Keep connected app-server and exec-server behavior portable across macOS and
  Linux unless the feature is explicitly platform-specific.
- Keep release, installation, and top-level documentation centered on Azel.
  Link upstream only for retained backend behavior that is not usefully
  duplicated here.

## Generated files

Do not hand-edit generated schemas or SDK protocol types. Use the owning
generator after changing its source:

| Source change                    | Regeneration command                                                            |
| -------------------------------- | ------------------------------------------------------------------------------- |
| Core configuration types         | `just write-config-schema`                                                      |
| App-server protocol              | `just write-app-server-schema`                                                  |
| Experimental app-server protocol | `just write-app-server-schema --experimental`                                   |
| Hook schema                      | `just write-hooks-schema`                                                       |
| Python SDK protocol types        | `cd sdk/python && uv run python scripts/update_sdk_artifacts.py generate-types` |
| Rust dependencies                | `just bazel-lock-update`                                                        |

The Python SDK generator reads schemas from its pinned runtime package. Update
that pin deliberately before regenerating types for a new runtime protocol.

## Validation

Run the Azel checks from the repository root. Live model tests require
separate opt-ins and signed-in harnesses.

```sh
just test --locked --cargo-profile dev-small -p 'azel-*' -p codex-tui
just test --locked --cargo-profile dev-small -p codex-cli -p codex-app-server-daemon --lib --bins
python3 -m unittest discover -s scripts -p 'test_*.py'
```

On macOS, run the native suite with the same progress reporting as CI.

```sh
python3 scripts/macos/prepare_fonts.py
swift build --package-path apps/macos --build-tests
python3 scripts/macos/run_tests.py "$(swift build --package-path apps/macos --show-bin-path)"
```

For Rust edits, finish with `just fix -p <crate-you-changed>` and `just fmt`
in `codex-rs`.

User-visible TUI changes require `insta` snapshot coverage. Review generated
snapshots rather than accepting them blindly. Shared `core`, `common`, or
`protocol` changes may require the complete test suite; see `AGENTS.md` for the
approval and sequencing rules.

The repository uses both Cargo and Bazel. When adding compile-time file access
such as `include_str!`, update the crate's Bazel data declarations as well as
its Cargo inputs.
