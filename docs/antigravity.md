# Antigravity in Azel

Azel runs Google's Antigravity CLI (`agy`) as a third harness beside Codex and
Claude Code. Antigravity conversations use the same transcript, tool cards,
approvals, pickers, and session lists in the terminal app and the macOS app,
and a conversation started in one can be continued in the other.

## Setting up

1. Install the Antigravity CLI from Google's official distribution:
   `curl -fsSL https://antigravity.google/cli/install.sh | bash`.
2. Run `agy` in a terminal and sign in with your Google account. The CLI owns
   the sign-in; Azel never sees it.
3. In Azel, pick **Antigravity** as the harness.

Azel looks for `agy` on `PATH`, then where Google's installer puts it
(`~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`), so the macOS app finds
it when it is opened from Finder or the Dock without a shell's `PATH`. Before
starting Antigravity, Azel checks that the installed release has the `acp`
command. Azel was tested with `agy` 1.5.26.

When something is missing, the error says what to do:

| Situation | What Azel shows |
| --- | --- |
| `agy` is not installed | The install command above |
| `agy` has no `acp` command | `agy update` |
| Not signed in | Run `agy`, sign in with Google, and try again |
| Quota reached | Antigravity's message, and `agy usage` to check the quota |
| A model or thinking level Antigravity does not offer | A warning; Antigravity keeps its own setting |

The macOS app connects to Antigravity in the background and stays quiet when
it is unavailable, until you pick Antigravity. **Settings → Harnesses** copies
the `agy` command for signing in.

## Using it

- **Pick the harness.** In the terminal app, the Message pane's harness picker
  shows `▲ Antigravity` (open it with a click, `Alt+H`, or **Switch harness**
  in the command palette). In the macOS app, the composer's harness menu lists
  Antigravity. As with the other harnesses, a chat can switch until its first
  message.
- **Models and thinking levels.** The model picker lists the Gemini models the
  installed Antigravity offers your account, orchestrators included, and the
  effort control lists the thinking levels each model offers (for example,
  Gemini 4 Hydrogen at Low or Medium). Both come from Antigravity's ACP session
  settings, not from a list inside Azel. Azel leaves out Antigravity's other
  models, such as Claude and GPT, and never runs a conversation on one: a
  conversation started on another model in `agy` moves to a Gemini model when
  Azel opens it. The toolbar and the macOS composer show the model and level
  Antigravity accepted, which can differ from the one picked when Antigravity
  refuses a choice.
- **Permissions.** The permission menu offers Antigravity's modes: Plan only
  (`plan`), Ask for approval (`default`), Accept edits (`accept-edits`), and
  Approve for me (`auto`). The macOS app also offers **Full Access**, which
  starts Antigravity with `agy acp --dangerously-skip-permissions`. You can
  switch permissions between turns in the same chat. Plan mode in the macOS
  composer selects `plan` and uses the regular process.
- **Approvals.** When Antigravity asks before an edit, command, or other tool,
  Azel shows the same approval card as for the other harnesses, with
  Antigravity's summary of the action. **Allow** lets that one action run.
  **Deny** tells Antigravity the user refused; it reports the tool as denied
  and leaves the files untouched.
- **Stopping.** Stopping a turn sends ACP's `session/cancel`. Any approval
  still waiting is answered as cancelled, and the conversation takes the next
  prompt normally.
- **Messages while it works.** A message sent while Antigravity is replying
  waits until that reply ends, then goes as the next prompt, because ACP has no
  way to add to a reply in progress. Queued messages follow in order.
- **Usage limits.** Antigravity meters each group of models separately, each
  with a five-hour and a weekly limit. Azel runs only the Gemini models, so it
  shows only their two limits: as two Antigravity rows in the terminal app's
  Status dashboard, below Codex's and Claude Code's, and in the macOS app's
  Antigravity usage meter, its pop-up, and **Settings → Usage**. A limit whose
  window has not started yet has no reset time.
- **Commands.** The slash menu lists the commands Antigravity advertises, such
  as `/goal` and `/schedule`, and sends them to Antigravity. Azel's `/compact`
  runs Antigravity's own `/compact`, and `/plan` switches plan mode.
- **Sessions and projects.** Recents lists every conversation Antigravity has
  saved, including ones started in `agy` itself, marked `▲`. Archive, delete,
  and project membership work as for the other harnesses.

## How Azel uses Antigravity

- **The official binary, unmodified.** Azel starts the `agy` you installed as
  `agy acp` and speaks the
  [Agent Client Protocol](https://antigravity.google/docs/ide/extensions/acp/)
  version 1 over its standard input and output. Chats in the same directory
  share an ACP server when they use the same launch flags. Azel passes
  `--process-per-session` on releases that support it so each chat’s worker
  releases its history when the chat closes or switches permissions. Antigravity remains the
  harness: its agent loop, tools, tool decisions, and permission settings work
  as they do in a terminal.
- **Azel identifies itself as Azel.** The `initialize` request names the client
  `azel` with Azel's version. Azel advertises no file-system or terminal
  capabilities, so Antigravity reads and writes files and runs commands itself
  rather than asking Azel to.
- **Your own sign-in and quota.** The CLI holds your Google credentials and
  applies your account's quota. Azel never reads Antigravity's credentials or
  files, calls Google services, or offers Antigravity's models to the Codex or
  Claude Code harnesses.
- **Reading the quota.** ACP reports no quota, so Azel runs
  `agy usage --json`, the command
  [Google documents for scripts](https://antigravity.google/docs/cli/commands/usage/),
  and reads what it prints. The command takes a few seconds and asks Google
  each time, so Azel shows the last answer at once and reads again in the
  background: when that answer is more than five minutes old, and after each
  Antigravity reply. Other groups' limits, limits counted in units rather than
  a percentage, and limits marked as not applying to the account are left out. `agy usage` is
  not available when signing in with a Gemini API key, so Azel then shows no
  Antigravity limits.
- **Separate display data.** Antigravity saves the conversations themselves.
  What Azel adds, such as archive state, each conversation's last model,
  thinking level, and mode, extra workspace directories, and the defaults for
  new conversations, is stored in `~/.codex/azel/antigravity-sessions.json`.
  Project membership lives in the [Azel project catalog](projects.md), keyed to
  Antigravity's data directory, `~/.gemini/antigravity-cli`, which Azel uses
  only as a name.
- **Opening and reopening.** The first time an Azel process opens a
  conversation, it uses `session/load`, which replays the conversation's
  messages and tool calls, and Azel rebuilds the transcript from that replay.
  Replayed turns have no timings. When `agy` exits unexpectedly, the next
  prompt starts it again and reattaches with `session/resume`, which replays
  nothing because the transcript is already on screen. Both reset the
  conversation to Antigravity's default model, so Azel applies the
  conversation's saved model, thinking level, and mode again right after.
- **Reading what Antigravity offers.** A conversation that has never received a
  prompt is not saved by Antigravity, so Azel reads the model catalog from an
  empty session that leaves nothing behind. Deleting a conversation runs
  `agy conversations clean --yes <id>`.

### Architecture

| Layer | Where | Role |
| --- | --- | --- |
| `azel-antigravity` | `codex-rs/antigravity` | Finds and checks `agy`, speaks ACP to `agy acp`, and reads `agy usage --json`. |
| `azel-antigravity-bridge` | `codex-rs/antigravity-bridge` | Runs the `agy acp` processes and conversations, applies settings, answers permission requests, translates ACP updates into app-server threads, turns, items, notifications, and approval requests, keeps conversations on Gemini models, and keeps the Gemini models' quota as a rate-limit snapshot. |
| Harness router | `codex-rs/tui/src/app_shell/harness_backend.rs` and `harness_backend/antigravity_*.rs` | Routes the terminal app's Antigravity sessions to the bridge. |
| Desktop server | `codex-rs/desktop-server` (`azel-desktop-server antigravity`) | Serves the bridge to the macOS app with the same requests it uses for Claude Code. |
| macOS app | `apps/macos` | Runs the desktop server as the Antigravity runtime. |

## Differences from the other harnesses

| Area | Antigravity in Azel |
| --- | --- |
| Fork and edit | In the macOS app, the branch icon copies through a finished turn. Editing a prompt retries in a new conversation from the preceding turn. Earlier cutoffs require an `agy acp` version that supplies message IDs and supports per-turn forks. |
| Rename | Antigravity names its conversations itself. |
| `azel resume <id>` | Opens Codex and Claude Code sessions only. Reopen Antigravity conversations from the session list in either app. |
| Usage limits | Read with `agy usage` after each reply and every five minutes, so they do not change during a reply. |
| Speed tiers | Antigravity has none; the speed control is hidden. |
| Full Access | Available in the macOS permission picker. |
| Messages while it works | Sent after the current reply ends. |
| Goals, Codex apps, voice | Codex only. |
| MCP servers and plugins | Managed with `agy mcp` and `agy plugin`. |
| Subagents | Antigravity's own agents do not appear as separate agent threads. |
| First listing | The terminal app waits up to three seconds for `agy` to start and list conversations; a slower start shows them on the next refresh. |

Each Azel process runs its own `agy acp` processes. Continue a conversation in
one app at a time, as you would with two `agy` terminals.

## Policy

Azel follows the
[Antigravity terms](https://antigravity.google/terms/) for software that works
with Antigravity: it runs the unmodified CLI you installed, relies on your own
sign-in, account, and quota, identifies itself honestly, and never reads or
relays Google credentials, calls private endpoints, or exposes Antigravity as
a model provider for other harnesses.
