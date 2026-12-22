# Cross-harness subagents on Mac

Click **Subagents** beside **Choose project** in a new chat, or the people icon next to **+** in an existing chat. The selection applies to the next message. After a successful send, the composer returns to **Default**.

- **Default** keeps the harness’s usual delegation behavior.
- **Disabled** asks the parent to work alone. Azel omits its agent tools and disables native delegation tools where supported.
- **Configured** lets you add rows for Codex, Claude Code and Antigravity. Choose a count, model and supported effort on each row, up to 16 agents total. Each harness uses its own local sign-in and usage allowance.

With **Require all selected agents** checked, Azel asks the parent to assign every slot. If the parent finishes early, Azel sends one reminder and assigns any remaining slots an independent review of the request. With the box unchecked, unused slots expire. A failed slot keeps its error and can be retried during the run. Azel never substitutes a different slot.

While a run is active, click the people icon to see assignments, transcripts, messages and results. You can message a running agent, stop it or give a finished agent another task while the parent is still coordinating. Stop in the main composer cancels the group. Tab queues a message for after the parent finishes synthesis.

## Runtime contract

The Mac runtime owns the roster and starts a private desktop helper for each run. The helper exposes the same MCP server, `azel_agents`, through Codex app-server configuration, Claude Code’s `--mcp-config` and Antigravity ACP session settings. These settings are scoped to dedicated processes. The terminal UI does not register this server.

| Tool | Caller | Purpose |
| --- | --- | --- |
| `azel_list_agents` | Anyone in the run | Read reserved IDs, configurations, attempts and states. |
| `azel_spawn_agent` | Parent | Assign a task and optional name to one reserved slot. Duplicate assignments with identical tasks return the existing state. |
| `azel_send_message` | Anyone in the run | Send to `parent` or an active slot such as `a2`. |
| `azel_wait` | Anyone in the run | Read up to three messages or completion reports. Supply `after` to replay from a sequence number. Each wait lasts at most 20 seconds. |
| `azel_get_result` | Parent | Read a slot’s latest status and report. |
| `azel_followup` | Parent | Start a new turn on a completed or failed slot, up to eight attempts including the first assignment. |
| `azel_interrupt_agent` | Parent | Stop one active slot. |

For example, the parent can call `azel_spawn_agent` with `{"slot":"a1","name":"Reviewer","task":"Check the changes for regressions."}`. The slot fixes the harness, model and effort. The helper derives the caller’s role from its socket. Child endpoints expose only list, send and wait. An attempt times out after an hour. Keep reports short. The parent receives up to 3,000 characters per result and the inspector can open the child’s transcript for the rest.

## Scope and recovery

Agents share the project’s files. Give each writer a separate area of responsibility. The parent passes task context explicitly and can answer questions during the run. A cross-harness assignment can send this context to another provider. Approval requests appear in the parent chat with the harness and slot.

Azel controls its own allocations. Codex and Claude Code also receive native delegation restrictions. Antigravity does not expose an equivalent verified switch, and a process with unrestricted shell access can launch other programs. Plan mode and sandbox permissions differ across harnesses. A custom Codex permission profile cannot be transferred to a different harness.

Azel stores run metadata, tasks, messages and reports in `$AZEL_HOME/desktop/agent-runs` (normally `~/.azel/desktop/agent-runs`). The harnesses retain their own transcripts. Reopening after an unexpected shutdown marks unfinished slots interrupted and leaves them stopped.

## Verification

Run `swift test --package-path apps/macos --filter AgentCoordinatorTests` for the offline checks. The live suite uses the three signed-in harnesses and consumes model usage. With a current Azel build installed, run it from the repository root.

```sh
AZEL_LIVE_AGENTS=1 AZEL_DESKTOP_HELPERS=/Applications/Azel.app/Contents/Helpers \
  swift test --package-path apps/macos --filter AgentLiveTests
```
