# Claude Code in Azel

> **Status: in development.** Claude Code sessions are not available in the TUI
> yet. This page describes the design the integration follows and tracks its
> progress.

Azel runs Claude Code alongside the Codex backend so you can use Anthropic and
OpenAI models in one workspace, each through its own harness and subscription.

## How Azel uses Claude Code

- **The official binary, unmodified.** Azel starts the `claude` binary you
  installed as a child process in headless mode, with stream-json input and
  output. Claude Code remains the harness: its tools, permission modes, hooks,
  MCP servers, skills, plugins, and `CLAUDE.md` files behave as they do in a
  terminal session. Azel never bundles, patches, or replaces the binary.
- **Your own sign-in.** Authentication belongs to Claude Code. Sign in with
  `claude auth login` in a terminal. Azel never reads, stores, or forwards
  Claude credentials or session tokens, and it starts `claude` with your
  environment unchanged so Claude Code chooses the authentication method.
- **Shared sessions.** Claude Code CLI and Claude app sessions live in
  `~/.claude/projects/<project>/<session>.jsonl`. Azel reads them in place and
  shows them together with your Codex sessions from `~/.codex`. Running sessions
  and their status come from `~/.claude/sessions`. Azel resumes, continues, and
  forks Claude sessions through `claude` itself and never edits transcript
  files, so the same sessions keep working in Claude Code.
- **Separate display data.** Anything Azel adds for its own display, such as
  pins or archive flags, is stored separately from both `~/.claude` and
  `~/.codex`.

## Supported Claude Code versions

Claude Code is closed source, so there is no upstream to merge. Azel records the
range of `claude` releases it has been tested against in
`codex-rs/claude-code/src/version.rs` and checks the installed release before
starting a session.

| Release                   | Behavior                                                   |
| ------------------------- | ---------------------------------------------------------- |
| Older than 2.1.332        | Refused; update with `claude update`                       |
| 2.1.332                   | Supported and tested                                       |
| Newer than 2.1.332        | Allowed with a warning that the release is untested        |

Azel also confirms that `claude --help` still lists every headless flag it
uses, so a release that drops one fails clearly before a session starts.

A weekly GitHub Actions workflow (`claude-code-compat.yml`) installs the newest
Claude Code release and fails when it falls outside the tested range, so new
releases are verified before Azel users run into them.

To support a newer release:

1. Install it and run the live tests (see the crate's documentation).
2. Record a fresh session into `codex-rs/claude-code/tests/fixtures/<version>/`,
   sanitized of local paths and account details, and keep the fixture tests
   passing against it.
3. Raise the tested release in `version.rs`. Raise the minimum only when Azel
   starts depending on behavior older releases lack.

## Feature parity

Azel keeps one layout and one set of controls for both harnesses. Features that
only one harness offers stay in place and show an unavailable state for the
other harness.

| Area                                      | Claude Code source                                     | Parity with Codex      |
| ----------------------------------------- | ------------------------------------------------------ | ---------------------- |
| Streaming text and reasoning              | Partial message events and thinking blocks             | Same                   |
| Commands, file edits, web search, MCP     | Bash, Edit/Write, WebSearch/WebFetch, `mcp__*` tools   | Same                   |
| Approvals and questions                   | Host-answered permission prompts, `AskUserQuestion`    | Same                   |
| Plan, hooks, compaction                   | Task tools, hook events, compaction boundaries         | Same                   |
| Models, effort, permission modes          | Claude Code's own models, effort levels, and modes     | Same controls          |
| Context and token usage                   | Usage and context reports                              | Same                   |
| Subagents and rate limits                 | Subagent task events, rate-limit events                | Close                  |
| Live command output                       | Progress heartbeats; output arrives on completion      | Close                  |
| Goals, guardian, realtime voice, plugins  | Not available                                          | Codex only             |

## Policy

Azel follows Anthropic's
[conditions for products built around Claude Code](https://code.claude.com/docs/en/legal-and-compliance):
it runs the unmodified binary, relies on each user's own installation and
sign-in, and never collects or intermediates Claude credentials.

## Progress

- [x] Backend crate: binary discovery and supported-version checks
- [x] Headless stream-json protocol and session process
- [x] Read-only index of Claude Code sessions in `~/.claude`
- [ ] TUI routing: harness selection, capability states, and the unified session list
