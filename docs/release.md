# Releasing Stagefright

A release publishes a Developer ID signed and notarized `Stagefright.zip` and `Stagefright.dmg` as a
GitHub release together with the Sparkle feed `appcast.xml`, and updates the `stagefright` cask in
`nielsmadan/homebrew-tap`. Installed apps check the feed of the latest release
(`releases/latest/download/appcast.xml`), so a release never writes to `main`.

## Cut a release

Releases use [`curtains`](https://github.com/nielsmadan/curtaincall) 2.4 or later
(`brew install nielsmadan/tap/curtaincall`). Run `just release` from a clean, current `main` checkout.
It proposes a version from the commits since the latest tag, runs `just check`, and asks for
confirmation: `y` publishes, a version or `patch`/`minor`/`major` revises the proposal, Enter cancels.

```sh
just release
just release minor
just release 0.2.0
just release --dry-run
just release patch --yes
```

`feat` proposes a minor bump, `fix`/`perf` a patch, and a breaking change a major bump (minor during
`0.x`). Maintenance-only changes need an explicit bump. The first release is 0.1.0. `--dry-run`
previews from local and origin state without running checks or preparation. A push that passed the
pre-push hook lets the release skip `just check` for the same tree within four hours.

After confirmation, `scripts/prepare_release.py` sets `CFBundleShortVersionString` in
`Packaging/Info.plist` to the release version and increments `CFBundleVersion`, and curtains adds the
release's entry to `CHANGELOG.md`. `just check-release-config vVERSION` then checks the result,
including the Sparkle public key, before curtains commits `chore: release VERSION`, signs the commit and
tag, and pushes both. The local command ends there and prints the workflow link; check the workflow
for the outcome. Never edit `CHANGELOG.md` or the version keys by hand.

## The release workflow

`.github/workflows/release.yml` runs on the tag push in four jobs:

- `build` (macos-26) validates the tag with `curtains ci validate-tag`, runs
  `just check-release-config <tag>` (the Info.plist version must equal the tag) and the release-script
  tests, imports the Developer ID certificate into a temporary keychain, and runs `just build release`
  with that identity. It notarizes and staples the app, runs `just package-dist`, signs, notarizes and
  staples the DMG, and runs `just check-dist`, which also renders `dist/stagefright.rb`. It signs the
  zip with Sparkle's `sign_update` (Sparkle 2.8.1 tools, checksum-pinned), writes the notes with
  `curtains ci notes`, and saves the zip, DMG, cask and notes as the `stagefright-release` artifact.
  Only this job holds the signing secrets.
- `publish` revalidates the tag, writes `appcast.xml` from the repository's empty feed plus this
  version (dated by the release commit, so a rerun produces the same file), and publishes it with the
  artifact through `curtains ci publish`.
- `homebrew` copies the rendered cask into `Casks/stagefright.rb` in the tap. It leaves a newer
  published cask in place and commits only on change.

A failed `publish` or `homebrew` job can be rerun; it reuses the signed build. Rerunning
`build` produces new signatures, which an already-published release refuses. Never replace a public
tag. A manual run (**Run workflow**) builds, signs and notarizes without publishing, as a rehearsal.

CI's `release-checks` job runs `just build release`, `just package-dist`, `just check-dist` and
`just check-release-config` on every push to main, on the same runner image as the release.

## Signing and Sparkle

`scripts/package-app.sh` copies `Sparkle.framework` from the SwiftPM build into
`Contents/Frameworks`; `Package.swift` adds the `@executable_path/../Frameworks` rpath. Release builds
are universal (`arm64` and `x86_64`). With `STAGEFRIGHT_SIGN_IDENTITY` unset the script signs ad hoc,
for local builds. With an identity it signs with the hardened runtime and a secure timestamp. Either
way it signs inside-out, following
[Sparkle's guidance for signing outside Xcode](https://sparkle-project.org/documentation/sandboxing/):
`Installer.xpc`, `Downloader.xpc` (keeping its entitlements), `Autoupdate`, `Updater.app`, the framework,
`Contents/Helpers/stagefright`, then the app, and verifies with `codesign --verify --deep --strict`.

**Check for Updates…** is in the Stagefright menu. The updater starts only in an app bundle whose
Info.plist has `SUFeedURL` and `SUPublicEDKey`. The feed lists each release's `CFBundleVersion` as
`sparkle:version` and its marketing version as `sparkle:shortVersionString`.

The cask installs `Stagefright.app`, links the helper as `stagefright` on `PATH`, and requires macOS
Sequoia or later.

## One-time setup

1. **Sparkle key.** Download the Sparkle 2.8.1 distribution and run `bin/generate_keys`. It stores
   the private key in your login Keychain and prints the public key. Sparkle's tool notes that one key
   can sign every app; pass `--account stagefright` for a key of its own. Put the public key in
   `Packaging/Info.plist` as the `SUPublicEDKey` string, then confirm with `just check-release-config`.
   Export the private key with `bin/generate_keys -x <file>` (with the same `--account`) for the
   `SPARKLE_PRIVATE_KEY` secret, and delete the file afterwards.
2. **Repository secrets** on `nielsmadan/stagefright`:

   | Secret | Value |
   | --- | --- |
   | `DEVELOPER_ID_CERT_BASE64` | The Developer ID Application certificate and key as a `.p12`, base64-encoded |
   | `DEVELOPER_ID_CERT_PASSWORD` | The `.p12` password |
   | `NOTARIZATION_APPLE_ID` | Apple ID used for notarization |
   | `NOTARIZATION_PASSWORD` | An app-specific password for that Apple ID |
   | `NOTARIZATION_TEAM_ID` | The Developer ID team ID |
   | `HOMEBREW_TAP_TOKEN` | A token that can push to `nielsmadan/homebrew-tap` |
   | `SPARKLE_PRIVATE_KEY` | The exported Sparkle private key |

3. **Workflow lock.** Generate `.github/workflows/actions.lock` with `gh actions-lock` after changing
   a workflow's actions.

Until step 1 is done, `just check-release-config` fails, and with it CI's `release-checks` job and
`just release`.
