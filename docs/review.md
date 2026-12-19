# Review requests on macOS

Run `just build` with the macOS 26 SDK or newer and open `build/Stagefright.app` on macOS 15 or later. You can copy the app to Applications and run it without the SwiftPM build directory. The app bundle contains the `stagefright` helper at `Contents/Helpers/stagefright` and the SwiftPM resource bundles under `Contents/Resources`. Builds are signed ad hoc by default. To use a local signing identity, set `STAGEFRIGHT_SIGN_IDENTITY` before building. `just build release` selects the release configuration.

Open Settings to add a binding. The GitHub CLI and Cloudflare CLI presets fill in the binding ID and credential variable. Choose or enter the absolute executable path, including a script if desired, enter the token, and describe its permissions for agents. Under **Attached commands**, add the absolute paths of other programs that may run with the token, such as `tofu` when it calls `gh`. Each needs a file name that differs from the binding’s other commands. Existing bindings can keep their empty description when rotating a token. On an edit, leave the replacement token blank to keep the existing token. [Binding revisions and Keychain behavior](execution.md)

Settings → Agents registers the packaged MCP helper in Codex or Claude Code, directly or through an existing global Loadout source. If you move the app after registering it, update the registration to point at the new location. The CLI works as soon as the app and a binding are ready. [Submitting with the CLI or MCP](agents.md)

In the packaged app, open Settings → Notifications and enable **Notify me when a new request arrives**. Allow notifications when macOS asks. Clicking a banner opens the inbox. The banner contains no command, directory, reason or token. An exact retry or a restart with pending requests does not produce another banner. System Settings → Notifications and Focus control how macOS presents it.

The menu-bar item opens the same resizable inbox as the global shortcut, Control–Shift–Command–R. Use Command–Up and Command–Down to move between requests, Command–Return to approve and Command–D to open the denial sheet. Shift–Command–Return submits the denial, with or without a reason. The Settings keyboard tab shows the shortcuts and whether macOS accepted the global binding. When a second opinion is configured, Command–L requests one for the displayed request.

The inbox, detail header and denial sheet identify the command by its executable name, arguments and working directory. Long summaries are shortened. The exact command section shows the versioned binding, its credential variable, the executable path and SHA-256, whether that executable is the binding’s own, attached to it or chosen by the agent, effective working directory and each argument separately. When the submitted directory differs from the effective path, the review shows both. Empty arguments appear as `""`. A program the agent chose is marked in the inbox and carries a warning. When the agent named it through a link with a different file name, the inbox and the review show the name it starts as. Strings are escaped for display, not for shell input. For long commands, scroll to the end of the exact command to enable approval. If the binding changes or is removed before approval, the request stays pending with approval disabled. Open Deny to edit the suggested resubmission reason. Changes to a binding’s description preserve its revision and any pending approvals.

The inbox footer tracks the latest activity during this app session. Once the request finishes, open its result to see the exit code, signal, timeout, launch failure, interrupted execution or denial reason. Ordinary executions include the captured, token-redacted standard output and error streams, with truncation marked separately for each. Interactive executions show the termination status. Closing the result returns to the selected pending request.

Quit stops new review decisions, cancels active interactive execution and waits for an ordinary running command to finish or reach its execution deadline. The local socket remains available during that wait. The next launch returns unclaimed approvals to the inbox for fresh review. Interrupted execution claims have an unknown outcome and are never replayed.

## Review an interactive command

An interactive request displays a keyboard symbol in the inbox and identifies the terminal requirement in the exact command section. Review its binding, program, arguments, directory and reason as usual. Choose **Approve & Open Terminal** or use Command–Return. Temporary grants and future auto-approval are unavailable for this mode.

Stagefright opens the macOS default executable handler if it supports opening `.command` scripts. It uses the built-in Terminal app when no compatible default is available or opening the default fails. The terminal may ask for confirmation to execute the handoff script. Allow it, wait for the approved command's own prompt, and enter your response there. Input masking is controlled by the command.

The terminal must attach within 60 seconds. The command then has a 15-minute execution deadline. One interactive session can be active at a time. Other interactive requests remain in the inbox for review after it finishes, and ordinary approved commands can run independently. Closing the terminal or quitting Stagefright cancels the active session. If opening or connecting to the terminal fails, check the default terminal settings and resubmit the request. The agent receives the resulting execution status. [Agent usage](agents.md#interactive-commands)

## Review a temporary grant request

The request footer shows the duration or **Until success**. **Grant & Run** authorizes the displayed scope and runs the first attempt. **Approve once** and its regular approval shortcut authorize only this execution. **Deny** applies to the whole request. Each later attempt requires the private handle and the same exact command, credential binding, and directory. Settings → Rules lists the grants and their expiry or success condition. Revoke a grant there to stop further attempts. [Temporary grants for agents](agents.md#temporary-grants)

## Auto-approve future commands

Review the exact command, then choose **Auto-approve similar requests…** in the footer. The rule takes effect on the next matching submission. The confirmation identifies the scope and links to the saved rule. The request used to create it stays pending. **Any session** covers CLI and MCP callers. **This session** requires a Codex thread with a session key. For an unpaired request, choose **Set up this session…** for pairing instructions or explicitly select **Any session**. Check the thread UUID against the one you intend to authorize and use **Verify Session Key File** to select its operator-held file. [Codex session setup](agents.md#session-specific-auto-approval)

**Exact arguments** compares the executable and every argument byte for byte, including empty arguments. **Regular expression** matches the entire command shown in the editor. For example, `gh pr view [0-9]+` allows `gh pr view 42` and sends `gh pr view 42 --json files` to manual review. A literal space separates arguments. Within an argument, a space displays as `\x20`, an empty argument as `''`, and other escaped bytes as `\xHH`. A wildcard can cross argument boundaries. Use `[^ ]+` to match one nonempty encoded word. Under **Test other arguments**, enter a JSON array such as `["pr", "view", "13", "--json", "files"]`. Stagefright displays and tests the encoded command it would match on submission. Expressions that exceed the evaluation budget fall back to manual review.

Every rule pins the binding revision, executable path and SHA-256, launch name and physical directory identity. Changing a token or replacing the binding requires reviewing a new request to create a rule for that revision. Review the rule list in **Settings → Rules**. **Revoke** returns queued approvals to the inbox and leaves commands that have already started to finish. A completed request shows the scope and pattern of its saved rule. **View rule** opens the matching entry in Settings. A revoked rule remains identifiable by its ID in the result. Automatic model scoring, when configured, runs independently of execution.

## Optional scoring

Open Settings → Scoring to enter either or both OpenRouter model IDs. The automatic model must support Decisions. It estimates material risk and whether the command matches the caller’s reason. The second-opinion model must support structured chat outputs. It provides a risk level, a recommendation, an explanation and, when it recommends denial, an editable denial draft. Leave either model blank to keep that assessment off.

Each model field shows its saved status alongside any unsaved change. **Configured** means the app has a model and a key for the selected source. After an assessment fails, that model shows the failure reason until a successful attempt or a relevant settings change.

Choose Stagefright Keychain to save a dedicated OpenRouter key, or launch the app with `OPENROUTER_API_KEY` and select that source. The chosen source is used without fallback. Model IDs and source are stored locally, separately from the key. Enabled scoring sends the executable path, whether the agent chose it, the name it starts as when different, exact arguments, effective working directory, submitted directory when different, caller’s reason, interactive mode, any requested grant, and binding ID and revision to OpenRouter. Stagefright does not send binding tokens, receipts, Codex thread IDs or terminal input and output as part of the assessment.

Automatic scoring runs for new requests and catches up on the pending inbox when enabled. A restart retries unfinished automatic assessments. Interrupted second opinions can be requested again. Starting an assessment moves its request to the back of the inbox. Completion does not move it. Both assessments are advisory and remain visible independently. For a current binding, the latest successful second opinion recommending denial can prefill the denial reason. A failed or pending assessment does not block manual review.

## Test with a disposable Keychain

In a debug build only, `STAGEFRIGHT_QA=1` uses the named Keychain file inside an explicit separate state directory. The app does not set the default Keychain. This mode also disables OpenRouter network calls and keeps any scoring key in memory. Use a short directory path so its Unix socket can be opened.

```sh
sf_test="$(mktemp -d /tmp/stagefright-qa.XXXXXX)"
security create-keychain -p stagefright-test-only "$sf_test/qa.keychain-db"
security unlock-keychain -p stagefright-test-only "$sf_test/qa.keychain-db"
STAGEFRIGHT_QA=1 STAGEFRIGHT_STATE_DIR="$sf_test" build/Stagefright.app/Contents/MacOS/StagefrightApp
```

In Settings add a binding for `/bin/echo`, with credential variable `STAGEFRIGHT_TEST_TOKEN`, description “Prints fixture arguments,” and a synthetic token. Point the submitting process at the same `STAGEFRIGHT_STATE_DIR`. Quit the test instance before deleting `"$sf_test/qa.keychain-db"` with `security delete-keychain`. Remove the disposable directory once finished.

## In-process integration

The app's `StagefrightRuntime` owns the paths, store, broker, event stream and socket. It resets unclaimed approvals and recovers interrupted claims while the socket endpoint lock is held.

`StagefrightDelegate.requestChanged` receives committed store changes on the main actor after the inbox updates. Use `.submitted(id)` for new requests only. Use `.stateChanged(id)` as a cue to read the current durable result. Events can arrive out of order across writer threads, and startup work must scan storage for anything committed before a previous process exited. The store emits updates after releasing the database lock. These hooks are in-process and are not reachable through the socket.

`ReviewModel` passes store events to its scoring controller. The app’s existing callback for other consumers remains independent. Each scoring kind has its own durable revision, and the store accepts a result only for the current attempt on a still-pending request.

The runtime separately wakes its Codex notice worker on terminal-state changes and at startup. That path does not depend on the review window's event stream or on scoring.
