# Submit requests from agents

Start the packaged Stagefright app and create a binding in Settings → Bindings. A binding pins an executable, any commands attached to it, and a locally stored credential. Neither the CLI nor MCP can create a binding, decide a request, or accept a token.

## CLI

The helper lives inside the app at `Contents/Helpers/stagefright`. From this checkout, `just build` creates the bundle used in this example. In the app, configure a binding named `fixture` for `/bin/echo`, with a test-only credential, before trying it.

```sh
sf="$PWD/build/Stagefright.app/Contents/Helpers/stagefright"
"$sf" --help
receipt="$("$sf" receipt)"
"$sf" submit --binding fixture --reason "Check exact argument passing" \
  --receipt "$receipt" -- 'a b' '' --literal
"$sf" result "$receipt"
```

To run another program with a binding’s credential, add `--command`. A command name alone picks the binding that covers it, for example a `tofu` attached to the `gh` binding. With `--binding`, an absolute path to a program the binding does not cover is also accepted and flagged for the reviewer.

```sh
"$sf" submit --command tofu --reason "Apply the staging stack" -- apply
"$sf" submit --binding gh --command "$PWD/scripts/release.sh" --reason "Publish the release" -- v1.2.0
```

`submit` returns immediately with a private receipt, a display ID and the current state. `--directory` overrides the current working directory. Every argument after `--` is sent separately and unchanged. The helper rejects arguments that are not valid UTF-8 before contacting the app. Quoting is for your shell. Stagefright does not run the arguments through a shell.

If you omit `--receipt`, the helper generates one. If it gets no response from the app after attempting submission, the error JSON still includes that receipt. Preallocate and save the receipt first when your client might lose the entire reply. To retry, reuse the receipt and every original field. An exact retry returns the original request's current state without creating another review. The display UUID cannot look up a result.

`result` returns the state and, when terminal, the execution result or denial reason if supplied. An execution that cannot be confirmed after a restart is `outcomeUnknown` and is never rerun automatically. CLI invocations emit one JSON object, except for help, the raw `receipt` command, and stdio MCP. Exit 2 indicates incorrect usage. Exit 1 indicates a client or broker error. A successfully retrieved denied or failed *request* is reported in JSON with CLI exit 0.

## Register the MCP server

In Settings → Agents choose Codex or Claude Code. Choose direct user configuration or, when found by Flyrail, a declared global Loadout source. Preview Install and Preview Update show the MCP server name, the embedded helper’s absolute path, its arguments, and the affected configuration files before you apply the change. A Loadout source has one registration shared by its affected agents, so updating or removing it from either agent's settings changes the same source entry. The preview shows the affected scope. Registered status describes Flyrail's owned entry. It does not show whether an already running agent has loaded the server.

For a direct registration, restart the host after applying or removing the entry. If Stagefright starts with `CLAUDE_CONFIG_DIR` set, direct Claude Code registration uses the `.claude.json` in that directory. For Loadout, run `loadout sync` after applying or removing the source registration, then restart the host. If you move the app, use Preview Update in Settings → Agents to point the registration at the new helper path. Stagefright can detect an update needed in a Loadout source when it can discover the original source. Preview Removal is available against the recorded installation even if the original Loadout setup has changed. Stagefright won't take over an unrelated entry with the same server name.

For a manual Codex registration, use the absolute path where you installed the app. If you move the app, update the registration before starting a new session.

```toml
[mcp_servers.stagefright]
command = "/Applications/Stagefright.app/Contents/Helpers/stagefright"
args = ["mcp"]
env_vars = ["CODEX_HOME"]
```

In another stdio host, set the same absolute command and argument. If the app runs with a separate `STAGEFRIGHT_STATE_DIR`, set only that path in the server's environment so the helper reaches the same socket. Do not add binding tokens to the host's MCP configuration or use an HTTP URL.

Call the read-only `list_bindings` tool with `{}` to discover available credentials by purpose. Each entry contains the binding ID accepted by `submit`, the executable’s filename, the filenames of its attached commands, and its user-written description. Several bindings can share the same command. A submission that names only that command then fails with `ambiguousBinding` and lists them. Existing bindings without a description return an empty string. Descriptions are guidance from the person who configured the binding. Stagefright does not verify provider scopes. If the reply contains `nextCursor`, pass it as `cursor` to read the next page.

```json
{"bindings":[{"binding":"gh-work","command":"gh","attachedCommands":["tofu"],"description":"Can open pull requests in work repositories."}]}
```

The `submit` tool takes a `binding`, a `command` or both, an array named `arguments`, an absolute `directory`, a `reason`, and an optional `receipt`. An app that predates commands reports `unsupportedFeature` for a submission with `command`. Save the receipt from its response. The `result` tool takes only that receipt. Callers on hosts other than Codex should look it up when they need the outcome. The helper uses newline-delimited UTF-8 JSON-RPC on stdio, advertises only tools, and does not require the MCP Tasks extension. [MCP stdio transport](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports)

## Interactive commands

Use `--interactive` when the program needs the reviewer to answer a prompt, enter a secret, or use a terminal interface. The same option works with primary, attached and agent-chosen commands. Pass the exact command and describe what the reviewer should do. For example, with a GitHub binding named `gh` and a repository secret to set, submit this command and let the reviewer enter its value when `gh` prompts.

```sh
receipt="$("$sf" receipt)"
"$sf" submit --binding gh --interactive --reason "Set the deploy token using the value entered by the reviewer" \
  --receipt "$receipt" -- secret set DEPLOY_TOKEN --repo OWNER/REPO
```

In MCP, pass these arguments to `submit`.

```json
{
  "binding": "gh",
  "arguments": ["secret", "set", "DEPLOY_TOKEN", "--repo", "OWNER/REPO"],
  "directory": "/path/to/project",
  "reason": "Set the deploy token using the value entered by the reviewer",
  "interactive": true
}
```

Interactive requests always require fresh human approval. Omit `--request-grant`, `--grant-key` and `--grant-handle` (MCP `requestGrant`, `grantKey` and `grantHandle`). Keep the interactive flag on exact receipt retries. The reviewer chooses **Approve & Open Terminal**, waits for the command's prompt, and enters input locally. Stagefright reports the exit status, signal, deadline, launch failure or unknown outcome through the receipt. Its execution result has `outputCaptured: false`, empty stdout and stderr and clear truncation flags. Terminal apps can retain their own scrollback. Use a new receipt to resubmit an interactive command after a failure. Both the app and helper need a version supporting interactive commands. [Interactive review](review.md#review-an-interactive-command)

## Temporary grants

Ask for a grant on the first submission. The CLI accepts `--request-grant until-success` or a positive whole duration such as `5m`, `1h`, or `6h`. MCP uses the optional `requestGrant` field on `submit`. Supported units are seconds (`s`), minutes (`m`), hours (`h`), and days (`d`), up to 2,147,483,647 seconds. The reviewer can grant the requested scope and run the command, approve one run, or deny it.

```sh
"$sf" submit --binding gh --command "$PWD/scripts/release.sh" --reason "Publish the release" --request-grant until-success -- v1.2.0
```

Keep the returned `grantHandle` and `receipt` private. The handle can authorize later runs only after the reviewer grants the scope. Look up the first result with its receipt. A decided grant request includes `grantAccepted`. If the release exits nonzero and the grant was accepted, submit the same command with the handle and a **fresh receipt** for the next execution.

```sh
"$sf" submit --binding gh --command "$PWD/scripts/release.sh" --reason "Retry after fixing the build" --grant-handle "$handle" -- v1.2.0
```

For MCP, replace `requestGrant` with `grantHandle` on each subsequent submission and omit `receipt` to generate a fresh one. Each execution keeps its own result and completion notice. Stagefright runs a command only when submitted.

For recovery after a lost response, preallocate two independent secrets with separate calls to `stagefright receipt`. Supply one as `--receipt` and the other as `--grant-key` (MCP `grantKey`) when requesting the grant. Replay with both secrets and the original fields to recover the existing submission. If the helper reports a transport error, retain the receipt and grant handle in its reply for this purpose. Result lookup requires only the receipt.

Both modes allow one approved or running attempt per grant. Wait for that attempt’s result before requesting the next. With until-success, exit zero closes the grant. A normal nonzero exit enables another attempt. A timeout, signal, failed launch, or unknown outcome closes the grant and requires a new review. A timed grant permits repeated executions until its deadline, measured from approval. It survives restarting Stagefright on the same boot. Restarting the Mac ends a timed grant. Expiry prevents new launches and lets an already-running command finish under its usual execution deadline.

Each grant covers the approved binding revision, pinned executable, launch name, exact arguments and physical working directory. When the request used a paired session, subsequent attempts also require that session and its key. A changed script needs fresh review. For expired, revoked or mismatched grants, submit a fresh request without the handle. Active grants are available under **Settings → Rules**.

## Session-specific auto-approval

A session grant uses both Codex’s thread UUID and a private key dedicated to that session. The usual Flyrail registration supports **Any session** rules. To enable **This session**, keep that registration and override the helper arguments for one Codex launch. Run the following in your own terminal. Replace the example directory with an existing directory on the MCP host that the agent’s shell and other agents cannot read. Keep key files outside repositories, shared MCP configurations, and agent-accessible state.

```sh
sf="/Applications/Stagefright.app/Contents/Helpers/stagefright"
key_dir='/absolute/path/to/your/private/directory'
key_file="$(mktemp "$key_dir/session.XXXXXXXX")" &&
  "$sf" receipt > "$key_file"
mcp_args="mcp_servers.stagefright.args=[\"mcp\",\"--session-key-file\",\"$key_file\"]"
codex -c "$mcp_args"
```

Record the file path for that session. In Stagefright, choose **This session**, compare the displayed UUID with the thread you started, and select the same file to verify the request. In the file picker, Command–Shift–G accepts the full path. To resume, reuse that file and the original thread UUID:

```sh
codex -c "$mcp_args" resume "$thread_id"
```

A new thread, a different key, or a request without the key requires manual review unless an **Any session** rule also matches. Stagefright accepts a private regular file owned by the current user containing 64 lowercase hex characters, optionally followed by a newline. Only the helper path and key-file path belong in launch configuration. Treat the key as a bearer credential: anyone able to read it and supply the thread ID can use that session’s rules. Unix owner-only permissions alone cannot isolate unrestricted processes running as your login user. Use session rules only when your host keeps that file private from other callers.

## Codex notices

Stagefright recognizes the Codex MCP client and reads the thread UUID from `tools/call` metadata supplied by the host. Tool arguments cannot set the thread or any callback destination. When a request reaches a terminal state, Stagefright attempts a local `codex queue --thread UUID --message … --resume`. The fixed message has only the display ID and state. Use `result` with the original receipt to retrieve completion, captured output for ordinary commands or the denial reason.

The app must be running under the same local home and Codex profile as the MCP host. By default that is `$HOME/.codex`. With a nondefault `CODEX_HOME`, set it when starting the app and forward it to the MCP helper as shown above. A Loadout source can store an explicitly configured absolute profile path from the running app as a literal. The helper's profile hint must match the app's environment before it launches Codex. The helper never selects the queued process's executable, working directory, environment, or remote endpoint.

Stagefright looks for `~/.local/bin/codex` as well as an executable on its own PATH and standard installation paths. This supports an app opened from Finder without a shell startup file. A successful queue command means Codex accepted the notice, not that the thread resumed or read it. If the tool is missing, the profile differs, or delivery fails or is interrupted, keep using receipt lookup. Stagefright never retries a claimed notice because it may already have reached the thread. Notification failures never change the request result.

## Run the isolated Codex fixture

Tested with the standalone Codex CLI 0.174.0 and Node 26.14.0. The regular Swift suite tests framing, receipts, notice recovery and profile matching, and direct and Loadout registration against disposable files. To exercise the signed helper from the actual bundle with two idle Codex threads and a fake model on loopback, run:

```sh
timeout 900 just build
STAGEFRIGHT_RUN_CODEX_FIXTURE=1 timeout 900 swift test --filter packedHelperAndRealCodexUseTheSameIsolatedIdleThreads
```

Set `STAGEFRIGHT_FIXTURE_HELPER` to test a separately packaged helper while the usual app bundle is in use. Set `STAGEFRIGHT_FIXTURE_CODEX` or `STAGEFRIGHT_FIXTURE_NODE` to an absolute executable path if the defaults (`~/.local/bin/codex` and `/opt/homebrew/bin/node`) don't match your machine. The fixture uses a temporary home, Codex profile, Keychain and Stagefright socket. It applies the real Flyrail registration there, then tests exact CLI argument passing and retries, an accepted and a denied submission through stdio MCP, and one result notice targeting each original thread. It finishes by reopening the broker and checking both receipts again.
