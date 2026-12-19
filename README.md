# Stagefright

Stagefright gives coding agents a local inbox for commands that need credentials. An agent submits an argument list, working directory, and reason. You review the request on your Mac. When you approve, Stagefright launches the binding’s executable, or another program the binding allows, once with its token in the child environment. The agent gets the command result or your denial reason through a private receipt.

## Build and launch

The app runs on macOS 15 or later. Building from source needs the macOS 26 SDK or newer from Xcode or compatible Command Line Tools, Swift 6.2 or later, and Just.

```sh
just build
open build/Stagefright.app
```

To work on Stagefright, run `just setup` once: it resolves the packages, installs the pinned formatter and linter with mise and the Git hooks, and checks the tools. `AGENTS.md` lists the development commands, and [Releasing](docs/release.md) describes the signed release, Homebrew cask and Sparkle updates.

Open **Settings → Bindings**, choose the Cloudflare or GitHub preset, select the installed executable, and enter its token and an agent-visible description of what it can do. Agents can discover available binding IDs and descriptions with the MCP tool `list_bindings`. For a mise install, use the path from `mise which cf` or `mise which gh`. Avoid wrappers or shims that depend on your shell’s PATH. For a script-based `cf` install, check that its interpreter is available to Stagefright. The Cloudflare preset uses `CLOUDFLARE_API_TOKEN` and the GitHub preset uses `GH_TOKEN`. You can create named bindings for different accounts or programs. Under **Attached commands**, add other programs that use the credential, such as `tofu` when it calls `gh`. Only the app manages these Keychain entries. [Credential and process boundaries](docs/execution.md)

Developers can browse the native UI with synthetic requests using `just workbench`. [Design workbench](docs/design/workbench.md)

## Try a request

With a binding named `cf`, use the embedded helper from this checkout. Approving a `--version` request checks setup without needing a Cloudflare API call.

```sh
sf="$PWD/build/Stagefright.app/Contents/Helpers/stagefright"
receipt=$("$sf" receipt)
"$sf" submit --binding cf --reason "Check the installed Cloudflare CLI version" \
  --receipt "$receipt" -- --version
```

To allow repeated commands, choose **Auto-approve similar requests…** in the footer of a pending request. Match exact arguments or a full-command regular expression, across all callers or one paired Codex session. Manage the saved rules in **Settings → Rules**. [Auto-approval rules](docs/review.md#auto-approve-future-commands)

Agents can also request **Until success** for a release retry or a timed grant such as **1h** for monitoring. Choose **Grant & Run** to allow repeat attempts of that exact command, or **Approve once** for a single execution. [CLI and MCP examples](docs/agents.md#temporary-grants)

Any command that needs your keyboard input can request `--interactive` (MCP `interactive: true`). Choose **Approve & Open Terminal** to answer the program’s prompts in your default macOS terminal. You can enter a GitHub secret value there, for example. The agent receives the execution status through its receipt. [Interactive commands](docs/agents.md#interactive-commands)

The counter shows the number of pending requests. Press **Control–Shift–Command–R** to open the review window. Use **Command–Up/Down** to select a request, **Command–Return** to approve, or **Command–D** to edit a denial. Retrieve the outcome with `"$sf" result "$receipt"`.

For agent sessions, open **Settings → Agents** to preview and install the MCP registration using Flyrail. Codex CLI 0.174.0 can receive a completion notice in the originating thread. Other stdio hosts can use the receipt to retrieve the same result. [Agent setup and delivery](docs/agents.md)

In **Settings → Scoring**, configure Camlock's decision model for automatic assessments or a completion model for **Command–L** second opinions. Requests under assessment move to the back in their relative order. Their positions stay fixed when the scores arrive. You make the final decision. [Review controls and scoring](docs/review.md)

## Execution and recovery

The GUI, CLI, and MCP server communicate over a private Unix socket on one Mac. The app persists requests, receipt verifiers, and outcomes in SQLite. Unclaimed approvals return to the inbox on restart. Interrupted execution claims have an unknown outcome and are never replayed. Each command gets a fresh private home. The executable, its scripts, and its descendants can read the credential. Ordinary command output is bounded and literal copies of the token are redacted. Interactive transcripts stay in the terminal session. [Credential and process boundaries](docs/execution.md) · [Local protocol](docs/ipc.md)

## Verify

```sh
timeout 900 swift test
timeout 900 just build
STAGEFRIGHT_RUN_CODEX_FIXTURE=1 timeout 900 swift test
```

The optional Codex fixture uses the packaged helper, an isolated Codex profile, and a loopback model. The real Cloudflare CLI smoke test uses a synthetic token and a loopback service. See the [fixture prerequisites](docs/agents.md).

## Artwork

The [Stagefright icon](Artwork/Stagefright.svg) combines two supplied Noun Project designs, [Modern Art by Olena Panasovska](https://thenounproject.com/icon/modern-art-1605690/) and [Stage by Berkah Icon](https://thenounproject.com/icon/stage-1340155/).
