<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/assets/azel-logo-dark-mode.png">
  <img src=".github/assets/azel-logo.png" alt="Azel" width="320">
</picture>

---

**A full-screen terminal workspace for Codex and Claude Code.**

Run agents, inspect tools, review edits, and manage every coding session from
both harnesses without leaving your terminal.

[Status](#status) · [Install](#install) · [Features](#features) ·
[Documentation](#documentation) · [Contribute](CONTRIBUTING.md)

</div>

<table>
  <tr>
    <td width="50%">
      <a href=".github/assets/main-tui.png"><img src=".github/assets/main-tui.png" alt="Empty Azel conversation with the orbiting Azel logo above the prompt"></a>
    </td>
    <td width="50%">
      <a href=".github/assets/latex-conversation.png"><img src=".github/assets/latex-conversation.png" alt="Azel rendering a LaTeX equation in a conversation with the session timeline open"></a>
    </td>
  </tr>
</table>

Azel is a terminal app for two coding-agent harnesses: OpenAI models through the
Codex Rust backend, and Anthropic models through the official Claude Code
binary. Each harness keeps its own subscription and login, and Azel reads the
sessions you already have in both.

## Status

| Harness     | Status      | Sessions shared with                  |
| ----------- | ----------- | ------------------------------------- |
| Codex       | Supported   | Codex CLI and Codex app (`~/.codex`)  |
| Claude Code | Supported   | Claude Code CLI and app (`~/.claude`) |

Choose a harness per session with the picker beside the model picker. See
[Claude Code in Azel](docs/claude-code.md) for how the integration works, the
supported Claude Code versions, and feature parity.

## Install

Install the latest release on macOS or Linux:

```sh
curl -fsSL https://raw.githubusercontent.com/looooonk/azel/main/scripts/install.sh | sh
```

The installer downloads the package for your CPU from the
[releases page](https://github.com/looooonk/azel/releases), verifies its SHA-256
checksum, and installs an `azel` launcher in `~/.local/bin`. Releases are alpha
previews, and the macOS builds are not yet signed.

To build from source instead, install [rustup](https://rustup.rs/), Git, CMake,
a C/C++ compiler, and `pkg-config`. Linux builds also require `bubblewrap`.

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

Azel uses the Codex login and saved chats already in your Codex home. Press
`Ctrl+D` to toggle the dashboard. Claude Code sessions use your existing
`claude` installation and its own sign-in (`claude auth login`). Azel never
reads Claude credentials.

### System requirements

| Platform | Supported releases                                      | Architectures           |
| -------- | ------------------------------------------------------- | ----------------------- |
| macOS    | macOS 12 and newer                                      | Apple Silicon and Intel |
| Linux    | Ubuntu 20.04+, Debian 10+, and compatible distributions | ARM64 and x86_64        |

Git is optional but highly recommended for the built-in repository and review
features. Realtime voice additionally requires macOS 14+ or a Linux distribution
with glibc 2.28+ and a working audio device. Claude Code support requires a
supported version of the official `claude` binary. Native Windows and WSL are
not currently supported.

## Features

|                            |                                                                                                                 |
| -------------------------- | --------------------------------------------------------------------------------------------------------------- |
| **Session-first workflow** | Create, search, resume, fork, rename, archive, and delete sessions from one dashboard.                          |
| **Live execution**         | Follow streaming responses and tool output while the agent works, with long results available in focused views. |
| **Built-in review**        | Inspect the complete edit set in a navigable, side-by-side diff before accepting the result.                    |
| **Visible agent state**    | Keep the plan, running tools, workspace changes, token usage, model, and reasoning effort in view.              |
| **Practical controls**     | Change models, permissions, appearance, authentication, and service tier without leaving the TUI.               |
| **Realtime voice**         | Talk with an agent through the isolated native voice helper; control the microphone and playback from the workspace. |
| **Extensible backend**     | Use MCP servers, plugins, skills, goals, and connected app-server or exec-server deployments.                   |
| **Session management**     | Manage Codex and Claude Code sessions together, including projects, ChatGPT app sessions, and Claude app sessions. |
| **LaTeX rendering**        | View rendered LaTeX math in supported terminals.                                                                |
| **TPS estimation**         | View live estimates of the model's output in tokens per second throughout a turn.                               |
| **Claude Code**            | Run Claude Code sessions in the same workspace, with the same pickers, tool views, agent views, and usage meters. |

<table>
  <tr>
    <td width="50%">
      <a href=".github/assets/tool-result.png"><img src=".github/assets/tool-result.png" alt="Expanded Azel tool output viewer"></a>
    </td>
    <td width="50%">
      <a href=".github/assets/file-diff.png"><img src=".github/assets/file-diff.png" alt="Azel side-by-side file diff viewer"></a>
    </td>
  </tr>
  <tr>
    <td><strong>Stay on top of tools.</strong> Open a focused result viewer for commands and other agent activity without losing the surrounding conversation.</td>
    <td><strong>Review the whole change.</strong> Move between changed files and inspect additions and removals in a full-screen diff.</td>
  </tr>
  <tr>
    <td width="50%">
      <a href=".github/assets/agent-communications.png"><img src=".github/assets/agent-communications.png" alt="Azel agent communications view with message lanes for the main agent and three subagents"></a>
    </td>
    <td width="50%">
      <a href=".github/assets/agent-trajectory.png"><img src=".github/assets/agent-trajectory.png" alt="Azel trajectory view listing a subagent's task, updates, and tool calls"></a>
    </td>
  </tr>
  <tr>
    <td><strong>Follow every agent.</strong> See the messages passed between the main agent and its subagents, and open any message to read it in full.</td>
    <td><strong>Retrace an agent's work.</strong> Open a subagent's trajectory to step through its task, updates, and tool calls turn by turn.</td>
  </tr>
</table>

## Updates

Managed installs check for new releases on startup and offer to update in place.
You can also update directly from the command line:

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
- [Claude Code in Azel](docs/claude-code.md)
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

Licensed under [Apache-2.0](LICENSE). Azel builds on Better Codex and retains
the notices required by the upstream Codex project; we thank the Codex team for
the backend. Claude Code is a separate product by Anthropic, installed and
licensed independently; Azel does not include or modify it.
