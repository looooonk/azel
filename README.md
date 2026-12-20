<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/assets/azel-logo-dark-mode.png">
  <img src=".github/assets/azel-logo.png" alt="Azel" width="320">
</picture>

---

**One workspace for Codex, Claude Code, and Antigravity.**

Work in the native macOS app or the full-screen terminal UI (TUI).
Start a conversation in either one and pick it up in the other.

[Install](#install) · [macOS workspace](#macos-workspace) ·
[Terminal UI](#terminal-ui) · [Documentation](#documentation) ·
[Contribute](CONTRIBUTING.md)

[![Azel on macOS with a project sidebar, a live conversation, and a side-by-side Git diff](.github/assets/workspace/git-diff.png)](.github/assets/workspace/git-diff.png)

</div>

## Features

### macOS workspace

Choose a project and an agent for each new chat. As the agent works, open
**Subagents** to see what it delegated or **Changes** to review the Git diff
alongside the conversation.

<table>
  <tr>
    <td width="50%" align="center">
      <a href=".github/assets/workspace/new-chat.png"><img src=".github/assets/workspace/new-chat.png" alt="Project and agent pickers above the message box"></a>
      <br><strong>New chat</strong>
    </td>
    <td width="50%" align="center">
      <a href=".github/assets/workspace/live-conversation.png"><img src=".github/assets/workspace/live-conversation.png" alt="A coding session with a test review underway and an option to queue a follow-up"></a>
      <br><strong>Live conversation</strong>
    </td>
  </tr>
  <tr>
    <td width="50%" align="center">
      <a href=".github/assets/workspace/subagent.png"><img src=".github/assets/workspace/subagent.png" alt="The test reviewer’s commands and findings next to the main conversation"></a>
      <br><strong>Subagent review</strong>
    </td>
    <td width="50%" align="center">
      <a href=".github/assets/workspace/completed-math.png"><img src=".github/assets/workspace/completed-math.png" alt="A Bayesian regression answer with typeset equations and a summary table"></a>
      <br><strong>Rendered math and tables</strong>
    </td>
  </tr>
</table>

Choose your theme and fonts, and set a default model, reasoning effort, and
permissions for each agent. **Statistics** breaks down token usage by agent
and model over a week, a month, or all time.

<table>
  <tr>
    <td width="33%" align="center">
      <a href=".github/assets/workspace/configuration.png"><img src=".github/assets/workspace/configuration.png" alt="Defaults for Codex, Claude Code, and Antigravity"></a>
      <br><strong>Configuration</strong>
    </td>
    <td width="33%" align="center">
      <a href=".github/assets/workspace/appearance.png"><img src=".github/assets/workspace/appearance.png" alt="Theme, color, contrast, and font controls"></a>
      <br><strong>Appearance</strong>
    </td>
    <td width="33%" align="center">
      <a href=".github/assets/workspace/statistics.png"><img src=".github/assets/workspace/statistics.png" alt="Monthly token usage chart and breakdown by agent and model"></a>
      <br><strong>Statistics</strong>
    </td>
  </tr>
</table>

### Terminal UI

Run `azel` in a project on macOS or Linux. Press `Ctrl+D` to toggle the
dashboard, where you can search, resume, fork, and archive sessions. While
an agent works, inspect a command’s full output, compare files side by side,
or trace a message from one agent to another.

<table>
  <tr>
    <td width="50%" align="center">
      <a href=".github/assets/tool-result.png"><img src=".github/assets/tool-result.png" alt="A completed command and its JSON output in the terminal viewer"></a>
      <br><strong>Tool output</strong>
    </td>
    <td width="50%" align="center">
      <a href=".github/assets/file-diff.png"><img src=".github/assets/file-diff.png" alt="A changed file with old and new lines side by side in the terminal"></a>
      <br><strong>File review</strong>
    </td>
  </tr>
  <tr>
    <td width="50%" align="center">
      <a href=".github/assets/agent-communications.png"><img src=".github/assets/agent-communications.png" alt="Message lanes connecting the main agent and three subagents"></a>
      <br><strong>Agent messages</strong>
    </td>
    <td width="50%" align="center">
      <a href=".github/assets/agent-trajectory.png"><img src=".github/assets/agent-trajectory.png" alt="A subagent’s task, updates, and tool calls in chronological order"></a>
      <br><strong>Subagent history</strong>
    </td>
  </tr>
</table>

The TUI also supports realtime voice, live tokens-per-second estimates,
and LaTeX rendering in compatible terminals. See the [Codex guide](docs/codex.md)
for MCP servers, plugins, skills, and goals.

## Install

Both the macOS app and the TUI support all three agents.

- [Codex](docs/codex.md) comes built in. Sign in with ChatGPT or an OpenAI API key.
- [Claude Code](docs/claude-code.md) uses your local `claude` installation. Run `claude auth login` to sign in.
- [Antigravity](docs/antigravity.md) uses your local `agy` installation. Run `agy` to sign in with Google.

### macOS desktop preview

On macOS 14 or newer, [build and open Azel.app from source](docs/install.md#native-macos-app).

### Terminal app

On macOS or Linux, install the latest terminal release with

```sh
curl -fsSL https://raw.githubusercontent.com/looooonk/azel/main/scripts/install.sh | sh
```

Once installed, type `azel` to start.

### Terminal system requirements

| Platform | Supported releases                                      | Architectures           |
| -------- | ------------------------------------------------------- | ----------------------- |
| macOS    | macOS 12 and newer                                      | Apple Silicon and Intel |
| Linux    | Ubuntu 20.04+, Debian 10+, and compatible distributions | ARM64 and x86_64        |

Git is optional but highly recommended for the built-in repository and review
features. Realtime voice additionally requires macOS 14+ or a Linux distribution
with glibc 2.28+ and a working audio device. Native Windows and WSL are not
currently supported.

<details>
<summary><strong>Build from source</strong></summary>

Install Rust through [rustup](https://rustup.rs/), plus Git, CMake, a C/C++
compiler, and `pkg-config`. Linux builds also require `bubblewrap`.

```sh
git clone https://github.com/looooonk/azel.git
cd azel/codex-rs
cargo install --locked just
just build --release
install_dir="$HOME/.local/share/azel/source/bin"
mkdir -p "$install_dir" "$HOME/.local/bin"
install -m 755 target/release/codex "$install_dir/azel"
install -m 755 target/release/codex-code-mode-host "$install_dir/"
install -m 755 target/release/codex-exec-server "$install_dir/"
ln -sfn "$install_dir/azel" "$HOME/.local/bin/azel"
```

See the [complete build guide](docs/install.md) for development tools, test
commands, and logging.

</details>

## Updates

Managed terminal installs check for new releases on startup and offer to
update in place. You can also update directly from the command line.

```sh
azel update
```

Rerunning the installer works as well.

## Documentation

- [Documentation index](docs/README.md)
- [Getting started](docs/getting-started.md)
- [Installation and development setup](docs/install.md)
- [Configuration](docs/config.md)
- [Authentication](docs/authentication.md)
- [Codex in Azel](docs/codex.md)
- [Claude Code in Azel](docs/claude-code.md)
- [Antigravity in Azel](docs/antigravity.md)
- [Sandboxing and approvals](docs/sandbox.md)
- [Skills](docs/skills.md)
- [Slash commands](docs/slash_commands.md)
- [Repository guide for contributors](docs/repository-guide.md)

## Community

Bug reports, feature ideas, documentation improvements, and focused pull
requests are welcome. If something is not working, check the
[existing issues](https://github.com/looooonk/azel/issues) and then
[open a report](https://github.com/looooonk/azel/issues/new/choose).
For larger changes, please start with an issue so the approach can be discussed
before implementation.

Read [CONTRIBUTING.md](CONTRIBUTING.md) for the development workflow and review
expectations.

## License

Licensed under [Apache-2.0](LICENSE).
