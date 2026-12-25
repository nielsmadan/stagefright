[private]
default:
    @just --list

# Prepare this checkout for work: dependencies, pinned tools, hooks, then verify.
setup:
    @swift package resolve
    @mise install
    @lefthook install
    @just doctor

# Verify the tools and checkout state this repo needs.
doctor:
    #!/usr/bin/env bash
    set -uo pipefail
    fail=0
    need() {
        if command -v "$1" >/dev/null 2>&1; then
            printf '  ok       %s\n' "$1"
        else
            printf '  MISSING  %-12s install: %s\n' "$1" "$2"; fail=1
        fi
    }
    need swift "install Xcode 26 or later"
    need python3 "brew install python"
    need ruby "brew install ruby"
    need mise "brew install mise"
    if missing=$(mise ls --current --missing 2>&1) && [ -z "$missing" ]; then
        printf '  ok       swiftformat, swiftlint\n'
    else
        printf '  MISSING  %-12s run: mise install\n' 'pinned tools'; fail=1
    fi
    need lefthook "brew install lefthook"
    need curtains "brew install nielsmadan/tap/curtaincall"
    if [ -f "$(git rev-parse --git-path hooks/pre-commit)" ]; then
        printf '  ok       git hooks\n'
    else
        printf '  MISSING  %-12s run: just setup\n' 'git hooks'; fail=1
    fi
    [ "$fail" -eq 0 ] && printf 'Everything in place.\n'
    exit $fail

# Build build/Stagefright.app; release is universal and signs with $STAGEFRIGHT_SIGN_IDENTITY (ad hoc by default).
build configuration="debug":
    @bash scripts/package-app.sh {{ quote(configuration) }}

run: build
    @build/Stagefright.app/Contents/MacOS/StagefrightApp

test:
    @swift test --no-parallel
    @python3 -B -m unittest discover -s scripts/tests

# Format and lint checks, without building.
check-static:
    @swiftformat --lint .
    @swiftlint --strict .

# Format check, lint, app build and tests. The pre-push gate.
check: check-static
    @just build
    @just test

format *files:
    @swiftformat {{ if files == "" { "." } else { files } }}

lint *files:
    @swiftlint --strict --force-exclude {{ if files == "" { "." } else { files } }}

lint-fix *files:
    @swiftlint --fix --force-exclude {{ if files == "" { "." } else { files } }}

# Zip and DMG of build/Stagefright.app in dist/.
package-dist:
    @bash scripts/package-dist.sh

# Verify build/Stagefright.app and dist/: universal binaries, Sparkle embedding and signatures, zip, DMG and cask.
check-dist:
    @bash scripts/check-dist.sh

# Fail unless Packaging/Info.plist is releasable (Sparkle public key, feed, versions); a tag must match the version.
check-release-config tag="":
    @python3 scripts/check_release_config.py {{ if tag == "" { "" } else { "--tag " + quote(tag) } }}

workbench state="inbox.selected":
    @bash scripts/workbench.sh {{ quote(state) }}

workbench-list:
    @cat design/catalog.json

clean:
    @rm -rf .build build dist

# Cut a release with curtains: --dry-run, patch|minor|major or X.Y.Z, --yes.
[positional-arguments]
release *args:
    @LEFTHOOK=0 curtains "$@"
