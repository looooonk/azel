# Codex in Azel

Azel runs OpenAI models through the Codex Rust backend built into this
workspace. You do not need a separate Codex installation: Azel ships the
backend, and it shares your login, settings, and sessions with the Codex CLI and
Codex app. Codex sessions use the same TUI as Claude Code sessions: the same
transcript, tool cards, approvals, pickers, dashboards, and agent views.

## Using it

- **Pick a harness per session.** New sessions start on whichever harness the
  picker to the left of the model picker shows (`◆ Codex ▾` or
  `✳ Claude Code ▾`). Open it with a click, `Alt+H`, or **Switch harness** in
  the command palette (`Ctrl+P`). A session can switch harnesses until its first
  message; after that the harness is fixed.
- **Sign-in.** The first launch opens authentication. Sign in with ChatGPT or
  an OpenAI API key; `/login` and `/logout` change it later. See
  [Authentication](authentication.md).
- **Models, effort, speed, permissions.** The model picker lists the models
  in Codex's catalog for your account, newest generation first, with names such
  as `GPT-6.3 Astra`. The effort slider offers the levels the selected model
  supports. Choose **Persistent** on Astra for longer-running tasks, or
  **Default** to use the model's own default. The speed picker offers the service tiers your model and
  account support, such as Fast. The permission picker offers Codex's modes:
  Read only, Ask for approval, Approve for me (Codex's automatic review answers
  approval requests instead of you), and Full access. See [Sandboxing and approvals](sandbox.md).
- **Audio and video.** Drop a recording into the macOS composer or paste its file
  path into the terminal composer. The TUI also accepts `/attach "path to file"`.
  WAV, MP3, M4A and Ogg recordings use Codex audio input. For an MP4 or WebM,
  Astra uses OpenAI’s Video Understanding app to read the selected file. Keep the
  video available on the local computer until the tool opens it. This workflow
  requires access to Video Understanding on your account. Videos can be up to
  512 MiB and audio recordings up to 50 MiB, subject to the TUI’s combined
  encoded attachment limit.
- **Settings.** Azel reads Codex's `config.toml` and writes its own changes to
  `azel.toml` beside it, so the Codex CLI and app keep their settings. See
  [Configuration](config.md).
- **Sessions.** The Sessions dashboard lists Codex and Claude Code sessions
  together, newest first, marking Codex sessions with `◆`. Resume, fork, rename,
  archive, delete, move into projects, and rewind work for both.
- **Commands.** Every command in [Slash commands](slash_commands.md) works in
  Codex sessions, including the ones only Codex supports, such as `/goal`,
  `/apps`, and `/voice`.
- **Subagents.** Each agent Codex spawns becomes an agent thread: the Agents
  dashboard lists it, its trajectory view shows its own turns, and the
  communications view shows the messages it exchanged with the other agents.
- **Usage.** The Status dashboard shows your Codex usage limits and reset times
  beside Claude Code's and Antigravity's. Every turn shows its duration and
  output speed.

Run a development build with your live subscriptions with `just azt` from the
directory you want to work in.

## How Azel uses Codex

- **The Codex backend, built in.** Azel compiles the Codex agent runtime from
  this repository and talks to it through the app-server v2 protocol. Codex
  remains the harness: its tools,
  sandboxing, approvals, MCP servers, plugins, skills, hooks, and `AGENTS.md`
  files behave as they do in the Codex CLI.
- **Where the backend runs.** By default Azel starts the app-server inside its
  own process. If Azel's local app-server daemon is running (see `/daemon`),
  Azel connects to it instead. `--no-daemon` always uses the in-process server,
  and `--remote ADDR` connects to another app-server, such as one reached over a
  WebSocket.
- **Shared sessions.** Codex CLI and Codex app sessions live in
  `~/.codex/sessions`, and archived ones in `~/.codex/archived_sessions`. Azel
  lists, resumes, forks, renames, and archives them through the app-server, as
  the other Codex clients do, so the same sessions keep working everywhere.
  The Sessions dashboard groups these chats using [Azel projects](projects.md).
- **Separate Azel data.** Azel's own settings, approval rules, and display
  caches live in `azel.toml`, `azel.exec-policy`, and `~/.codex/azel/`, apart
  from the files the Codex CLI and app use.

### Architecture

| Layer | Where | Role |
| --- | --- | --- |
| Codex backend | `codex-rs/core` and the other upstream crates | The agent runtime: model requests, tools, sandboxing, approvals, and session storage. |
| App-server | `codex-rs/app-server*` | Serves the backend over the v2 protocol, in process, as a local daemon, or remotely. |
| App-server launch | `codex-rs/tui/src/app_server_launch.rs` | Chooses, starts, and connects to the app-server a TUI session talks to. |
| Harness router | `codex-rs/tui/src/app_shell/harness_backend.rs` | Implements the shell's backend trait over Codex's app-server session and the Claude Code bridge, routing each call by thread. |

Codex thread IDs are UUIDv7, which is how the router tells them apart from
Claude Code sessions.

## Keeping up with Codex

The Codex backend comes from [openai/codex](https://github.com/openai/codex),
which this repository tracks as its `upstream` remote. Merging upstream into
`main` brings in backend changes, and each Azel release ships the backend it was
built with. Azel keeps its own code in `codex-rs/tui`, the `azel-*` crates, and
small, isolated edits to upstream files, so those merges stay cheap. See the
[repository guide](repository-guide.md).

Codex refreshes its model catalog for your account, so new models can appear in
the model picker before Azel updates.

## Feature parity

Azel keeps one layout and one set of controls for both harnesses. The
[Claude Code parity table](claude-code.md#feature-parity) compares them area by
area. Goals, guardian review, realtime voice, and Codex apps exist only in
Codex sessions; Claude Code sessions keep the same layout and show them as
unavailable.
