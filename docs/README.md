# Azel documentation

This directory documents Azel. The application retains many Codex backend
interfaces and drives the separately installed Claude Code binary, so some pages
link to upstream Codex or Claude Code documentation for the underlying
configuration or protocol. Those links are references, not statements that
Azel has the same terminal experience or release path.

## Using Azel

- [Getting started](getting-started.md)
- [Install the terminal app](install.md#install-a-github-release)
- [Install or build the native macOS app](install.md#native-macos-app)
- [Configuration](config.md)
- [Authentication](authentication.md)
- [Codex in Azel](codex.md)
- [Claude Code in Azel](claude-code.md)
- [Antigravity in Azel](antigravity.md)
- [Sandboxing and approvals](sandbox.md)
- [Skills](skills.md)
- [Project instructions with `AGENTS.md`](agents_md.md)
- [Slash commands](slash_commands.md)
- [Non-interactive execution](exec.md)
- [Execution policies](execpolicy.md)

The full-screen application also shows contextual key bindings along the
bottom of each focused view. Prefer those hints over memorizing a global key
map because available actions depend on the active view.

## Contributing

- [Contributor workflow](../CONTRIBUTING.md)
- [Repository map and maintenance boundaries](repository-guide.md)
- [Repository-specific agent instructions](../AGENTS.md)
- [Release process](../RELEASING.md)
- [App-server API reference](../codex-rs/app-server/README.md)
- [Python SDK](../sdk/python/README.md)
- [TypeScript SDK](../sdk/typescript/README.md)

The upstream Codex repository remains useful when investigating retained
backend behavior, and Claude Code's own documentation covers its harness. Azel-specific UI, packaging, and contributor guidance
in this repository takes precedence when the two projects differ.
