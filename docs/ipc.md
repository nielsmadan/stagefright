# Stagefright local IPC v1

The app and CLI share `IPCRequest`, `IPCResponse` and the payload types in `StagefrightCore`. The app serves `submit`, `result` and `list_bindings`. Approval, denial, execution, scoring and settings stay in-process.

## Transport

`StagefrightPaths.configured()` defaults to `~/Library/Application Support/Stagefright`. An absolute `STAGEFRIGHT_STATE_DIR` can select a separate private directory. Use the same setting for the app and client. The app owns `requests.sqlite3` and listens on `control.sock` inside that directory. The directory, socket, database and its sidecars, and lock files must be owned by the effective user, have no group or other mode permissions, and have no granting ACL entries. This includes inherited ACL grants. The server and client verify the peer's effective user ID. There is no network listener.

Send one frame and read one response per connection. Each frame starts with a four-byte unsigned big-endian length followed by that many bytes of UTF-8 JSON. Frames must be nonempty and cannot exceed 128 KiB for requests or 512 KiB for responses. The server closes incomplete or oversized frames. The default socket deadline is five seconds and at most eight accepted connections are served at once. The endpoint lock prevents two app instances from handling requests simultaneously.

## Requests

A submission is the following object. `codexThreadId` and `codexEnvironment` are optional hints supplied by the Codex host integration and never accepted as MCP tool arguments. `binding` selects the credential and an optional `command` selects the program. Send either or both. Callers do not provide environment overrides, credentials or callback addresses.

- Without `command`, the binding’s own executable runs.
- A command name or absolute path that a binding covers runs that binding’s pinned executable. A binding covers its own executable and the commands attached to it in Settings. An absolute path is also matched after resolving symbolic links.
- With `command` alone, the one active binding that covers it is used. No covering binding yields `unknownBinding`. Several yield `ambiguousBinding`, and the message lists their IDs.
- With both, an absolute path that the binding does not cover runs that file. The app resolves it and pins the SHA-256 of the target at submission. The review flags it as chosen by the agent. A file name that the binding does not cover is rejected.
- When an absolute `command` has a different file name from the program it resolves to, the program starts under the submitted file name as `argv[0]`.

```json
{
  "version": 1,
  "method": "submit",
  "binding": "gh",
  "arguments": ["repo", "view"],
  "directory": "/path/to/project",
  "reason": "Inspect the repository",
  "receipt": "64 lowercase hexadecimal characters",
  "codexThreadId": "12345678-9abc-4def-8123-456789abcdef",
  "codexEnvironment": {"home": "/path/to/home", "codexHome": "/path/to/home/.codex"}
}
```

A paired Codex helper also sends an optional `sessionKey` on local IPC submissions. It requires a `codexThreadId`. The app derives a fingerprint, and stores only that fingerprint with the request. The MCP tool schema has no key or thread argument. Rule creation and revocation are local review actions. A fresh match can return `approved` immediately. An identical receipt retry returns the existing state without scheduling execution again.

Send the optional Boolean `interactive: true` for an execution that needs the reviewer's terminal input. It requires manual approval, regardless of matching rules. Omission and `false` select ordinary execution and are equivalent for receipt retries. Interactive submissions reject `grantMode` and `grantHandle`. The selected execution mode is part of the durable reviewed snapshot and exact receipt match.

To request a temporary grant, send `grantMode` (e.g. `until-success` or `5m`) and an independently generated `grantHandle` (64 lowercase hexadecimal characters). Keep both the handle and receipt to replay this submission. After the reviewer grants access, send only the handle with the same command scope and a fresh receipt for each additional execution. The store persists the handle digest. A busy, expired, or out-of-scope handle yields `invalidRequest`. [Grant examples and recovery](agents.md#temporary-grants)

Generate and retain the receipt before the first attempt with `RequestReceipt.generate()`. It is a bearer token with 256 random bits. The store persists its SHA-256 verifier, not the token. On retry, send the same receipt and all the same submission fields. An exact match returns the existing request and its current status, even after the active binding changes or is retired, or the directory disappears. Reusing the receipt with different fields returns `receiptConflict`. Naming the binding and letting the command select it are different submissions. Arguments and paths are compared byte for byte as UTF-8. Changing them, the reason or the origin requires a new receipt and a new review.

```json
{
  "version": 1,
  "method": "result",
  "receipt": "64 lowercase hexadecimal characters"
}
```

Result lookup accepts the receipt only. A UUID is a display identifier, not a credential. An unknown or malformed receipt yields `requestNotFound`. All methods reject extra fields and require integer version 1. Submit requires a binding ID, a command or both, an absolute working directory, a nonblank reason and at most 256 NUL-free arguments totalling at most 64 KiB before JSON encoding.

## Responses

For discovery, send `{"version":1,"method":"list_bindings"}`. The response contains a `catalog` object with up to 16 active bindings sorted by ID. Each entry has `binding`, `command` (the executable basename), `attachedCommands` (the basenames of attached executables) and `description`. Pass an optional `cursor` containing the preceding page’s `nextCursor` to continue. Changes to descriptions take effect immediately and preserve the credential revision. Discovery requires an app that supports this method. Opening an existing database migrates it to schema 8. Earlier app versions reject this schema, protecting interactive approvals from older execution behavior.

Successful submit and result responses share this shape.

```json
{
  "version": 1,
  "result": {
    "id": "12345678-9abc-4def-8123-456789abcdef",
    "state": "pending"
  }
}
```

After a decision on an initial grant request, `grantAccepted` records whether the reviewer selected **Grant & Run**. The submit replay and the result lookup report the same decision.

States are `pending`, `approved`, `running`, `succeeded`, `failed`, `denied` and `outcomeUnknown`. The final four states include `completion`. A denial uses `{"denied":{"reason":"..."}}` when a reviewer supplies a reason, or `{"denied":{}}` otherwise. An unknown outcome uses `{"outcomeUnknown":{}}`. The execution completion uses this shape.

```json
{
  "execution": {
    "_0": {
      "termination": {"exited": {"status": 0}},
      "stdout": "command output",
      "stderr": "",
      "stdoutTruncated": false,
      "stderrTruncated": false
    }
  }
}
```

Other termination values use `{"signaled":{"signal":15}}`, `{"timedOut":{}}` or `{"notStarted":{"message":"..."}}`. The core bounds ordinary stdout and stderr separately to 16 KiB, and the runner is responsible for redacting them before storage. Interactive execution results include `"outputCaptured": false`, empty stdout and stderr and false truncation flags. The core removes any stream content before storing an interactive result. Responses omit the receipt, submission inputs, binding configuration, score and Codex origin.

Errors use `{"version":1,"error":{"code":"requestNotFound","message":"No request matches this receipt."}}`. Codes are `malformedRequest`, `unsupportedVersion`, `invalidRequest`, `unknownBinding`, `ambiguousBinding`, `receiptConflict`, `requestNotFound` and `internalError`.

## In-process lifecycle

`RequestStore` provides synchronous thread-safe SQLite operations. Changing or reactivating a binding creates an immutable version, and retirement blocks new submissions while preserving existing snapshots. Every binding requires a Keychain account and an environment variable name. `RequestService` records the effective directory path, device and inode from the same directory descriptor. It retains the original directory string for byte-exact receipt retries. An idempotent retry returns the existing result without reinspecting the directory or changing the stored snapshot.

The pending queue reads persisted positions. Starting a batch of scoring attempts moves the selected pending requests to the tail in their current relative order and gives each a new revision. Only the active revision of a still-pending request can complete. Completion leaves the queue in place regardless of recommendation or failure. Scores never make a decision.

Approval and denial compete for `pending`. Only a fresh, in-process approval of the reviewed snapshot can authorize a claim. Finishing requires the matching `ExecutionClaim`. Call `recoverInterruptedExecutions()` exclusively at app startup, in the `UnixSocketServer` `beforeServing` callback. It returns unclaimed approvals to `pending` and converts interrupted claims to `outcomeUnknown`. Neither case starts a command on restart. [Credential broker and execution behavior](execution.md)

Codex notice claims live in a separate delivery table. They become eligible when the associated request has a terminal result. Claim before running the native queue command and record whether it was queued or failed. Recover interrupted notice claims under the same endpoint lock at startup. They are never requeued and do not affect receipt lookup. Only the app's configured local profile can be used to deliver a notice. [Agent registration and notice behavior](agents.md)
