# Changelog

`curtains` writes each release's section from its commit messages when the release is cut.
Don't edit this file by hand or add an `Unreleased` section; `curtains` refuses to release while
one is present.

## 0.1.1 - 2026-12-22

### Fixes

- Build the fractional CFBundleVersion fixture independent of the current build (#4)

## 0.1.0 - 2026-12-21

### Features

- Add Stagefright credential approval app
- Let agents discover credential bindings
- Notify reviewers of new requests
- Let bindings run other commands
- Add native design workbench
- Show MCP server details in registration previews
- Show readiness for each scoring model
- Add persistent command auto-approval rules
- Improve auto-approval rule setup and review
- Grant command retries until success or expiry
- Check for updates with Sparkle
- Support interactive terminal commands

### Fixes

- Clarify request identity and review outcomes
- Expose removefile on the macOS 26 SDK
- Skip swiftlint pre-commit hook on excluded Swift paths
