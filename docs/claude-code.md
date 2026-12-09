# Claude Code in Azel

Azel runs Claude Code alongside the Codex backend so you can use Anthropic and
OpenAI models in one workspace, each through its own harness and subscription.
Both harnesses share one TUI: the same transcript, tool cards, approvals,
pickers, dashboards, and agent views.

## Using it

- **Pick a harness per session.** The Message pane's toolbar has a harness
  picker to the left of the model picker (`◆ Codex ▾` or `✳ Claude Code ▾`).
  Open it with a click, `Alt+H`, or **Switch harness** in the command palette
  (`Ctrl+P`). A session can switch harnesses until its first message; after
  that the harness is fixed and the picker shows it without an arrow. `/new`
  and `/clear` start a fresh session that can switch again. A draft typed
  before switching moves to the new session.
- **Without a Codex sign-in.** On this machine, the sign-in screen also offers
  **Use Claude Code**. Azel remembers that choice in its own store and opens
  Claude Code directly on later launches, until you sign in to Codex with
  `azel login`. A config that forces a login method keeps the screen. While
  Azel starts this way, `azel resume` and `azel fork` list and reopen Claude
  Code sessions, with `--last` and `--all` as usual. `azel resume <id or
  title>` and `azel fork <id or title>` find a Claude Code session on any
  local launch, signed in to Codex or not.
- **Models, effort, speed, permissions.** The model picker lists Claude Code's
  models, newest release first and the strongest family first within a
  release, and starts new sessions on the model Claude Code recommends. The
  effort slider offers Claude Code's levels (low to max), and Ultracode past
  max where Claude Code offers it: xhigh effort with multi-agent workflows on
  every task, which `/effort ultracode` turns on in Claude Code. The speed
  picker offers fast mode on models that support it, and the permission picker
  offers Claude Code's modes: Plan only, Ask for approval, Accept edits,
  Approve for me (auto mode), and Full access. The Settings dashboard lists the
  same modes for Claude Code sessions. A mode shows as current once Claude Code
  accepts it, and when Claude Code changes mode itself, such as entering plan
  mode or leaving it after you approve a plan, both controls follow. Azel
  remembers the last choices for new Claude Code sessions in its own store,
  never in Codex's `config.toml`.
- **Sessions.** Recents lists chats by their last sent message. Each row uses
  `◆` for Codex or `✳` for Claude Code. Resume, fork, rename,
  archive, delete, move into projects, and rewind (edit an earlier prompt and
  fork from it) work for both.
- **Commands.** Azel's own commands work in both harnesses. In Claude Code
  sessions the slash popup also lists Claude Code's commands, skills, and
  plugin commands (marked `✳`), and commands only Codex supports, such as
  `/review`, `/init`, and `/memory`, go to Claude Code's versions instead. `/ps`
  lists background tasks, `/clean` stops them, `/mcp` lists Claude Code's MCP
  servers, `/plugins` its enabled plugins, and `/compact` runs Claude Code's
  compaction.
- **Waiting on a signal.** Background shell commands, `Monitor` watches, and
  background subagents stay running items until Claude Code reports them
  finished. While they run, the composer border shows what the session is
  waiting for, such as `⧗ Wait for CI to finish · /ps`.
- **Subagents.** Each `Agent` call becomes an agent thread: the Agents
  dashboard lists it, its trajectory view shows its own turns, and the
  communications view shows the task it was given and the report it sent back.
- **Usage.** The Status dashboard shows the limits and reset times of every
  harness's subscription side by side, each row marked with its harness's
  icon. Every turn shows its duration and output speed.

Run a development build with your live subscriptions with `just azt` from the
directory you want to work in.

## How Azel uses Claude Code

- **The official binary, unmodified.** Azel starts the `claude` binary you
  installed as a child process in headless mode, with stream-json input and
  output. Claude Code remains the harness: its tools, permission modes, hooks,
  MCP servers, skills, plugins, and `CLAUDE.md` files behave as they do in a
  terminal session. Azel never bundles, patches, or replaces the binary.
- **Your own sign-in.** Authentication belongs to Claude Code. Sign in with
  `claude auth login` in a terminal. Azel never reads, stores, or forwards
  Claude credentials or session tokens. Claude Code inherits your authentication
  settings. If you set a relative `CLAUDE_CONFIG_DIR`, Azel resolves it before
  starting a session in another directory.
- **Shared sessions.** Claude Code CLI and Claude app sessions live in
  `~/.claude/projects/<project>/<session>.jsonl`. Azel reads them in place and
  shows them together with your Codex sessions from `~/.codex`. New sessions,
  resumes, forks, and renames all go through `claude` itself, so the same
  sessions keep working in Claude Code. Deleting a saved session in Azel removes
  its transcript, subagent transcripts, file backups, and saved environment.
  Closing a temporary side chat deletes that chat. Once its process exits,
  Azel removes the subagent records Claude Code created for it.
- **Separate display data.** What Azel adds for its own display, such as
  archive state and the defaults for new sessions, is
  stored in `~/.codex/azel/claude-sessions.json`, apart from both `~/.claude`
  and Codex's own data. The Sessions dashboard tracks project membership in
  the [Azel project catalog](projects.md).
- **Full access is opt-in.** Azel launches `claude` with
  `--allow-dangerously-skip-permissions`, which makes bypass mode selectable
  without turning it on, the way Codex lets you pick full access. Sessions use
  bypass mode only when you choose Full access.

### Architecture

| Layer | Where | Role |
| --- | --- | --- |
| `azel-claude-code` | `codex-rs/claude-code` | Finds and version-checks `claude`, speaks its stream-json and control protocol, and indexes `~/.claude`. |
| `azel-claude-bridge` | `codex-rs/claude-bridge` | Runs Claude Code sessions and translates them into app-server threads, turns, items, notifications, and approval requests. |
| Harness router | `codex-rs/tui/src/app_shell/harness_backend.rs` | Implements the shell's backend trait over Codex's app-server and the bridge, routing each call by thread. |
| Harness UI | `codex-rs/tui/src/harness.rs`, `app_shell/harness_picker.rs` | The harness picker, Claude Code permission menu, model presets, and background-task hint. |

Azel remembers the harness of each Claude Code session it lists or opens,
including sessions with a UUIDv7. An unrecognized UUIDv7 follows the Codex
path. Azel gives each prompt it sends a transcript record ID equal to its
turn ID, which is how rewinding finds where a turn began.

## Supported Claude Code versions

Claude Code is closed source, so there is no upstream to merge. Azel records the
range of `claude` releases it has been tested against in
`codex-rs/claude-code/src/version.rs` and checks the installed release before
starting a session.

| Release                   | Behavior                                                   |
| ------------------------- | ---------------------------------------------------------- |
| Older than 2.1.332        | Refused; update with `claude update`                       |
| 2.1.332 through 2.1.334   | Supported range, with live fixtures from both endpoints    |
| Newer than 2.1.334        | Allowed with a warning that the release is untested        |

Azel also confirms that `claude --help` still lists every headless flag it
uses, so a release that drops one fails clearly before a session starts.
Rewinding uses `--resume-session-at`, which `--help` does not list; the live
tests cover it.

A weekly GitHub Actions workflow (`claude-code-compat.yml`) installs the newest
Claude Code release and fails when it falls outside the tested range, so new
releases are verified before Azel users run into them.

To support a newer release:

1. Install it and run the live tests:
   `just test -p azel-claude-code --run-ignored only`.
2. Record a fresh session into `codex-rs/claude-code/tests/fixtures/<version>/`,
   sanitized of local paths and account details, and keep the fixture tests
   passing against it.
3. Raise the tested release in `version.rs`. Raise the minimum only when Azel
   starts depending on behavior older releases lack.

## Feature parity

Azel keeps one layout and one set of controls for both harnesses. Where only
one harness has a feature, Azel either rebuilds it from what the other offers
or leaves it to the harness that has it.

| Area | Claude Code source | Parity with Codex |
| --- | --- | --- |
| Streaming text, reasoning, output speed | Partial message events and thinking blocks | Same |
| Commands, file edits, reads and searches | Bash, Edit/Write/NotebookEdit, Read/Grep/Glob | Same cards and diffs |
| MCP calls and web search | `mcp__*` tools, WebSearch | Same |
| Approvals, questions, plans | Host-answered permission prompts, `AskUserQuestion`, `ExitPlanMode` | Same |
| Models, effort, speed, permissions | Claude Code's models, effort levels, fast mode, and permission modes | Same controls |
| Context, token usage, compaction | Result usage, model context windows, `/compact` | Same |
| Subscription limits | Rate-limit events and usage reports | Same |
| Subagents | `Agent` calls and subagent messages | Same views |
| Background work | Background shell, `Monitor`, task events | Rebuilt: running items, border hint, `/ps`, `/clean` |
| Sessions and projects | `~/.claude` transcripts, `claude --resume/--fork-session` | Same |
| MCP servers and plugins | `mcp_status`, settings | Listed; manage them with `claude` |
| Live command output | Output arrives when a command finishes | Close |
| Goals, guardian review, realtime voice, Codex apps | Not available | Codex only |

## Policy

Azel follows Anthropic's
[conditions for products built around Claude Code](https://code.claude.com/docs/en/legal-and-compliance):
it runs the unmodified binary, relies on each user's own installation and
sign-in, and never collects or intermediates Claude credentials.

## Progress

- [x] Backend crate: binary discovery and supported-version checks
- [x] Headless stream-json protocol and session process
- [x] Read-only index of Claude Code sessions in `~/.claude`
- [x] TUI routing: harness selection, capability states, and the unified session list
- [ ] Managing Claude Code MCP servers and plugins from Azel (listed today)
- [ ] Streaming live command output for running Claude Code commands
