# Stagefright

macOS app (SwiftPM, Swift 6.2, macOS 15+) that gives coding agents a local inbox for commands that need
credentials: the app reviews and runs them, the embedded `stagefright` helper is the agents' CLI and MCP
server. Users and setup: `README.md`.

## Commands

| Command | Description |
| --- | --- |
| `just setup` | Resolve packages, install the mise-pinned swiftformat and swiftlint, install the Lefthook hooks, run `doctor`. |
| `just doctor` | Report missing tools and hooks. |
| `just build [release]` | Package `build/Stagefright.app` with `scripts/package-app.sh`. `release` is universal; `STAGEFRIGHT_SIGN_IDENTITY` selects Developer ID signing, ad hoc otherwise. |
| `just run` | Build and run the debug app. |
| `just test` | `swift test` and the release-script tests in `scripts/tests/`. |
| `just check-static` | `swiftformat --lint` and `swiftlint --strict`, at zero findings. |
| `just check` | `check-static`, `build` and `test`. Pre-push runs it through `curtains run`, so pushing needs `curtains` on `PATH`. |
| `just format` / `just lint` / `just lint-fix` | Formatter and linter, optionally on given files (the pre-commit hook passes staged Swift files). |
| `just package-dist` | Zip and DMG of `build/Stagefright.app` in `dist/`. |
| `just check-dist` | Verify the release app, zip, DMG and rendered cask. CI runs `build release`, `package-dist` and `check-dist` on every push to main. |
| `just check-release-config [TAG]` | Fail unless `Packaging/Info.plist` has the Sparkle feed and public key and valid versions (matching `TAG` if given). |
| `just workbench [STATE]` | Native design workbench with synthetic requests (`docs/design/workbench.md`). |
| `just release [--dry-run]` | Release with `curtains`; the tag push runs `release.yml`. See `docs/release.md`. |

## Layout

- `Sources/StagefrightCore/`: models, SQLite request store, socket IPC, paths and approval rules. `CSQLite` wraps the system SQLite.
- `Sources/StagefrightBroker/`: Keychain credentials and the process runner; only the app links it.
- `Sources/StagefrightClient/` and `Sources/stagefright/`: the helper CLI and MCP server.
- `Sources/StagefrightApp/`: the SwiftUI/AppKit app: review window, settings, scoring, notifications, Sparkle updates (`Updates.swift`) and the design workbench.
- `Packaging/Info.plist`: the app's Info.plist, including the version and Sparkle keys. `homebrew/stagefright.rb.in`: cask template. `appcast.xml`: the empty Sparkle feed each release adds its version to.
- `scripts/`: packaging, dist checks, release preparation, cask rendering, appcast update and the curtains policy `release.json`.

## Gotchas

- The bundle exists only through `scripts/package-app.sh`, which embeds `Sparkle.framework` in `Contents/Frameworks` (found through the `@executable_path/../Frameworks` rpath in `Package.swift`) and signs inside-out: Sparkle's XPC services, `Autoupdate`, `Updater.app`, the framework, the helper, then the app. Never sign with `--deep`.
- The updater starts only inside a `.app` whose Info.plist has `SUFeedURL` and `SUPublicEDKey`. `SUPublicEDKey` stays empty until the maintainer generates the Sparkle key, so `just check-release-config`, CI's `release-checks` job and `just release` fail until then.
- Versions live in `Packaging/Info.plist`; the release stage sets `CFBundleShortVersionString` and bumps `CFBundleVersion`, which the appcast uses as `sparkle:version`. Do not edit them by hand.
- Keychain access is tied to the signing identity of the app that created the item: ad hoc debug builds and the Developer ID release are different apps to Keychain.
- `StagefrightAppTests` import the executable target. The workbench builds the same target with `-DSTAGEFRIGHT_WORKBENCH` in `.build/design-workbench`, so keep `@main` conditional.
- The release workflow publishes `appcast.xml` as a release asset; `SUFeedURL` points at the latest release's copy. `CHANGELOG.md` is written by `curtains`; never edit it by hand.

## Interactive commands

Use a shared interactive execution path for every command Stagefright can launch, regardless of executable, subcommand, or provider. The approved command owns its prompts and input handling. Use examples such as `gh secret set` to validate the same workflow through Stagefright's normal approval and credential handling.

## Docs

- `docs/overview.md`: map of the docs.
- `docs/release.md`: release flow, signing and the one-time secrets and Sparkle key setup.
