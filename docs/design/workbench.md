# Stagefright design workbench

The catalog opens the application's SwiftUI views in a separate macOS window. Reviewers use the inbox to inspect an agent's reason, check the exact executable, arguments and directory, read assessments, and decide whether a credentialed command may run. The catalog lets designers and developers inspect these tasks with synthetic data.

## Open a state

Use the same Swift, macOS SDK and Just installation as the app. Run these commands from the repository root.

```sh
just workbench                       # Open the selected request
just workbench inbox.long            # Start at the long command
just workbench inbox.interactive     # Inspect an interactive approval
just workbench notifications.denied   # Inspect permission guidance
just workbench-list                  # Print the inventory as JSON
just workbench --check               # Compile and verify IDs and source paths
```

Use the **Preview** picker to switch states, and **Appearance** for system, light or dark. In a populated inbox, select either row and scroll the exact arguments. Use `inbox.retired` to see a request whose binding was removed. In `inbox.result`, click the latest result to inspect a failed command. `inbox.interactive` shows an interactive approval and `inbox.interactive-result` shows its status-only result. In the denial preview, edit the suggested reason. Closing the draft returns to the inbox. The notification switch exercises a simulated permission result. Changes last for the current scenario.

Each surface in [the inventory](../../design/catalog.json) has a stable ID, source path, runnable state IDs, and outstanding coverage. For example, this prints the source and state IDs for the inbox:

```sh
jq '.[] | select(.id == "inbox") | {source, states: [.states[].id]}' design/catalog.json
```

## Visual and interaction conventions

The inbox uses a resizable split view with a 940 × 610 pt default and 760 × 470 pt minimum. The sidebar carries the pending count and request list. The detail pane gives the caller's reason and advisory assessment above the exact command, with the human decision controls anchored at the bottom. The app uses system typography, semantic foreground colors, native controls and materials. Binding IDs, paths, literal arguments and shortcuts use monospaced text. The request detail uses 22 pt horizontal padding and 16 pt between sections. Settings use compact forms in a 620 × 395 pt scene. Check both system appearances and the minimum inbox size before changing these layouts.

## Fixtures and fidelity

[Workbench entry and adapters](../../Sources/StagefrightApp/DesignWorkbench.swift) use [fixed request fixtures](../../Sources/StagefrightCore/WorkbenchFixtures.swift). The build uses a dedicated SwiftPM scratch directory and the STAGEFRIGHT_WORKBENCH flag. The catalog has its own app identity and never starts the production application delegate. It uses no request socket, token store, model provider, or global shortcut registration.

Inbox selection, scrolling, text layout and form controls use the app's own views. The disconnected inbox labels review actions as disabled, including after scrolling to the last argument. The denial preview renders the sheet contents independently. Settings previews show the pane contents without the shipping tab bar. Menu-bar behavior, executing decisions, OS permission prompts and other uncovered paths belong to the [packaged-app workflow](../review.md).

The baseline was inspected at the default size and at 760 pt wide, with light and dark empty states, a long command, a denial draft and permission guidance. Bindings and notifications were compared with packaged-app captures. Live scoring, agent setup and system-level behavior have no visual baseline here.

## Publication and history

The source baseline for onboarding is `9e5da2de5f814469d71d2468f5c5d69a47cc612f`. The catalog starts with the working-tree changes on top of that revision. The local bundle is `build/Stagefright Design Workbench.app`. No online host or access policy is configured. Builds and captures stay outside Git. There are no retained historical preview URLs.

Use `git show <revision>:design/catalog.json` to resolve IDs at that revision and `git log --follow -- Sources/StagefrightApp/ReviewWindow.swift` for the inbox source history. Run the revision's own workbench and locked dependencies in a separate checkout to render it again. A new render is distinct from a capture retained at the time.
