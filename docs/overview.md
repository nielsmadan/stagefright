# Documentation

Stagefright is a macOS app that gives coding agents a local inbox for commands that need
credentials. The app stores requests in SQLite, shows them for review and runs approved commands with
the binding's token from Keychain. The `stagefright` helper inside the app bundle is the agents' CLI and
MCP server, talking to the app over a private Unix socket.

The [README](../README.md) is the user manual. `AGENTS.md` holds contributor and agent guidance and the
development commands.

- [agents.md](agents.md): the CLI, MCP registration, session-specific rules, Codex notices and the
  isolated Codex fixture.
- [review.md](review.md): the review window, auto-approval rules, optional scoring and testing with a
  disposable Keychain.
- [execution.md](execution.md): the credential broker, Keychain storage and process boundaries.
- [ipc.md](ipc.md): the local socket protocol.
- [design/workbench.md](design/workbench.md): the native design workbench and its fixtures.
- [release.md](release.md): releasing, signing, notarization, the Homebrew cask, Sparkle updates and
  the one-time release setup.

Open work: cadet project `stagefright`.
