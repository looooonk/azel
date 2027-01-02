# Cross-harness subagents on Mac

Click **Subagents** beside **Choose project** in a new chat, or the people icon next to **+** in an existing chat. The picker applies to the next message.

- Click **+** next to Codex, Claude Code or Antigravity to add an agent with the model and effort shown. Use **−** to remove one. You can mix agents across harnesses. Each active slot needs local processes and a socket, so the machine’s available resources determine how many can run. Each uses its own harness’s sign-in and usage allowance.
- Click the harness name to choose a model and adjust effort. You can do this before adding any agents, and the picker keeps the choice for the next one you add. Changes to selected agents apply immediately. To mix models within a harness, select **Add another model**, choose the settings, then click **Add**.
- The menu beside **Next message** controls delegation. **Use all** requires every selected agent. If the parent leaves agents unassigned after a reminder, they independently review the request. **As needed** tells the parent it may delegate without asking, and to do so only when agents would improve the result or finish it sooner.

Choose **Automatic** to clear the selection and use the harness defaults, or **Off** to clear it and ask the parent to work alone. Both keep the model and effort chosen for each harness. After a successful send, the composer returns to your default subagents, models and efforts.

Antigravity’s orchestrators delegate to agents of their own, so the picker leaves them out. They remain available as the main model of an Antigravity chat.

## Default subagents

**Settings → Configuration → Default subagents** sets the agents every message starts with, in new and existing chats. It uses the same picker. Agents added there start as **As needed**, because a default also covers small messages. It’s **Automatic** until you change it. To set only the model and effort each harness’s agents start with, choose them there without adding agents.

A selection in the composer replaces the defaults for one message. Three kinds of message skip them:

- A slash command in Claude Code or Antigravity, which the harness only recognizes when it’s sent alone.
- The first message in a copied Claude Code chat, including an edited message. Claude Code saves the copy on its first turn.
- Any message the defaults can’t apply to, such as when a model is no longer available or the chat has an active goal.

In the last two cases the message is sent without them and Azel shows the reason.

## Following the work

Click the people icon during a run or open **Subagents** in the conversation inspector. Agents appear when they receive their first task. Each keeps its project palette color across follow-ups. Each agent’s task count includes the first assignment and any follow-ups. Sending a message to a running agent does not add a task.

Select an Azel agent to see its **Timeline**. Each dot marks a task. Expand an entry to read the task, messages and report. **View transcript** opens that task’s conversation, including its tool calls. Use the arrows to move between tasks or **All tasks** to read the full transcript. The timeline shows idle gaps of at least a minute when the start and end times are available. For older runs, Azel recovers task descriptions and start times from the harness transcript when it can match them to the saved reports.

You can message a running agent, stop it or give a finished agent another task while the parent is still coordinating. Stop in the main composer cancels the group. Tab queues a message for after the parent finishes synthesis.

## Messages

Open **Subagents → Messages** to see the current Azel run. Time flows downward. Each arrow starts at the sender’s dot and points to the recipient. Click a row to read or copy the saved text. Click a subagent’s column heading to open its transcript. The back arrow returns to your place in the diagram. The filter menu lets you switch runs or narrow the diagram to exchanges **With Main** or **Between subagents**.

Scroll sideways to see more agents or click the double chevrons to reveal an endpoint. The arrow keys move between messages and columns. Live runs follow new messages at the bottom. Scroll up to pause or use the down button to return to the latest message.

The diagram uses Azel’s saved mailbox. Older runs without timestamps show the recorded sequence and omit tasks whose start times were never saved. Native harness agents outside an Azel run have no Azel mailbox.

## Runtime contract

The Mac runtime owns the roster and starts a private desktop helper for each run. The helper exposes the same MCP server, `azel_agents`, through Codex app-server configuration, Claude Code’s `--mcp-config` and Antigravity ACP session settings. These settings are scoped to dedicated processes. The terminal UI does not register this server.

| Tool | Caller | Purpose |
| --- | --- | --- |
| `azel_list_agents` | Anyone in the run | Inspect attempts, activity, idle seconds and pending user decisions. |
| `azel_spawn_agent` | Parent | Assign a task and optional name to one reserved slot. Duplicate assignments with identical tasks return the existing state. |
| `azel_send_message` | Anyone in the run | Send to `parent` or an active slot such as `a2`. |
| `azel_wait` | Anyone in the run | Read up to three messages or completion reports. Supply `after` to replay from a sequence number. Each wait lasts at most 20 seconds. |
| `azel_get_result` | Parent | Read a slot’s latest status and report. |
| `azel_followup` | Parent | Reuse a completed, failed or interrupted slot. Optionally pass `fresh: true` to start a new conversation. |
| `azel_review_request` | Parent | Inspect a pending one-time invocation by slot. Returns the tool, arguments, context and a unique `request_id`. |
| `azel_answer_request` | Parent | Answer that request with `slot`, `request_id` and a decision of `approve`, `decline` or `ask_user`. |
| `azel_interrupt_agent` | Parent | Stop one starting or running assignment and free the slot for follow-up. |

For example, the parent can call `azel_spawn_agent` with `{"slot":"a1","name":"Reviewer","task":"Check the changes for regressions."}`. The slot fixes the harness, model and effort. The helper derives the caller’s role from its socket. Child endpoints expose only list, send and wait. Azel sets no deadline for an assignment and no cumulative limit on assignments or messages. Keep reports short. The parent receives up to 3,000 characters per result and the inspector can open the child’s transcript for the rest.

## Parent review

In **Full Access**, a child can still need permission for an individual tool call. When `waitingFor` is `parentApproval`, `azel_wait` returns immediately. Azel also alerts active Codex and Claude Code parents during their turn. Antigravity receives alerts on its next wait or when it finishes its turn. The parent can keep working while the child waits.

The parent inspects the exact invocation before deciding. It can approve or decline that call once, or leave the decision to you with `ask_user`. The child keeps its turn and the other agents keep working. Choose **Take over** in the chat to reserve the decision for yourself. A resolved, interrupted or superseded request cannot be answered again.

The parent may receive a child’s tool arguments across providers. Alerts omit them. Questions, human-only requests, broader permissions, network checkpoints and requests without complete one-time review details stay with you. Requests with more than 8 KiB of review details also stay with you to avoid truncated previews. Other permission modes and independent read-only reviews keep the usual manual approvals.

## Scope and recovery

The parent can use `azel_list_agents`, `azel_wait` or `azel_get_result` to see an agent’s activity and `idleSeconds`. `waitingFor` identifies a pending `parentApproval`, `userApproval` or `userInput` decision. After ten minutes without visible activity, Azel sends one reminder per quiet period unless the slot is waiting for a decision. Silence by itself never stops a task.

The parent can wait or call `azel_interrupt_agent` and then `azel_followup`. By default the follow-up resumes the conversation. If the conversation is unavailable, the parent can supply a self-contained task with `fresh` set to `true`. The slot keeps its history and links to earlier transcripts. Check for partial work before retrying. A new conversation does not undo changes or grant permission to bypass a user decision.

Agents share the project’s files. Give each writer a separate area of responsibility. The parent passes task context explicitly and can answer questions during the run. A cross-harness assignment can send this context to another provider. The parent chat shows the slot awaiting review. Requests for your input take priority over parent reviews.

Azel controls its own allocations. Codex and Claude Code also receive native delegation restrictions. Antigravity does not expose an equivalent verified switch, and a process with unrestricted shell access can launch other programs. Plan mode and sandbox permissions differ across harnesses. A custom Codex permission profile cannot be transferred to a different harness.

Azel stores run metadata, tasks, messages and reports in `$AZEL_HOME/desktop/agent-runs` (normally `~/.azel/desktop/agent-runs`). Runs that never assigned an agent aren’t stored. The harnesses retain their own transcripts. Reopening after an unexpected shutdown marks unfinished slots interrupted and leaves them stopped.

## Verification

Run `swift test --package-path apps/macos --filter 'AgentCoordinatorTests|AgentDefaultsTests|AgentApprovalTests'` for the offline checks. The live suite uses the three signed-in harnesses and consumes model usage. With a current Azel build installed, run it from the repository root.

```sh
AZEL_LIVE_AGENTS=1 AZEL_DESKTOP_HELPERS=/Applications/Azel.app/Contents/Helpers \
  swift test --package-path apps/macos --filter 'AgentLiveTests|AgentRecoveryLiveTests|AgentApprovalLiveTests'
```
