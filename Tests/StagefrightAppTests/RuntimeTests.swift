import Foundation
import Security
@testable import StagefrightApp
import StagefrightBroker
import StagefrightCore
import Synchronization
import Testing

#if DEBUG
@Test(.timeLimit(.minutes(1)))
@MainActor
func interactiveReviewUsesTheRuntimeLauncherAndReturnsItsOutcome() async throws {
    let fixture = try RuntimeFixture()
    defer { fixture.remove() }
    let openings = Mutex(0)
    let opener = try TerminalLauncher(helperURL: URL(fileURLWithPath: "/bin/echo")) { _, completion in
        openings.withLock { $0 += 1 }
        completion(false)
    }
    let runtime = try fixture.start(terminalLauncher: opener)
    try fixture.bind(using: runtime)
    let submitted = try fixture.submit("prompt", interactive: true)
    let model = ReviewModel()
    model.connect(runtime)
    let presentation = try #require(model.selection.presentation)
    model.setPresented(true, for: presentation)
    model.setEndVisible(true, for: presentation)
    #expect(model.selected?.request.interactive == true)
    model.prepareRule(presentation)
    #expect(model.ruleDraft == nil)
    let decision = try #require(model.approve(presentation))
    await decision.value
    let result = try fixture.result(submitted.receipt)
    #expect(result.completion == .execution(ExecutionResult(
        termination: .notStarted(message: CredentialBrokerError.terminalUnavailable.localizedDescription), outputCaptured: false
    )))
    #expect(openings.withLock { $0 } == 1)
    await runtime.beginShutdown().value
}

@Test(.timeLimit(.minutes(1)))
@MainActor
func grantDecisionRunsOneReleaseAttemptAtATime() async throws {
    let fixture = try RuntimeFixture()
    defer { fixture.remove() }
    let runtime = try fixture.start()
    try fixture.bind(using: runtime, script: "#!/bin/sh\ntest -f ready\n")
    let handle = try RequestReceipt.generate()
    let receipt = try RequestReceipt.generate()
    let request = SubmitRequest(binding: "fixture", arguments: [], directory: fixture.paths.directory.path,
                                reason: "Release", receipt: receipt, grantMode: .untilSuccess, grantHandle: handle)
    guard case .success(let pending) = try fixture.client.request(.submit(request)) else {
        Issue.record("Expected a pending grant request")
        return
    }
    let model = ReviewModel()
    model.connect(runtime)
    let presentation = try #require(model.selection.presentation)
    model.setPresented(true, for: presentation)
    model.setEndVisible(true, for: presentation)
    let first = try #require(model.approve(presentation, grantRequestedScope: true))
    await first.value
    #expect(try fixture.result(receipt).state == .failed)
    #expect(try fixture.result(receipt).grantAccepted == true)
    #expect(try runtime.store.request(pending.id)?.request.grantMode == .untilSuccess)
    await runtime.beginShutdown().value

    let resumed = try fixture.start()
    try Data().write(to: fixture.paths.directory.appendingPathComponent("ready"))
    let retry = SubmitRequest(binding: "fixture", arguments: [], directory: fixture.paths.directory.path,
                              reason: "Retry release", receipt: try RequestReceipt.generate(), grantHandle: handle)
    guard case .success(let attempt) = try fixture.client.request(.submit(retry)) else {
        Issue.record("Expected the grant to survive restart")
        return
    }
    await resumed.broker.waitForActiveExecution()
    #expect(try resumed.store.request(attempt.id)?.state == .succeeded)
    #expect(try resumed.store.approvalRules().isEmpty)
    await resumed.beginShutdown().value
}

@Test(.timeLimit(.minutes(1)))
@MainActor
func ruleEditorSavesFutureApprovalsAndRevocationSurvivesRestart() async throws {
    let fixture = try RuntimeFixture()
    defer { fixture.remove() }
    let runtime = try fixture.start()
    try fixture.bind(using: runtime)
    let seed = try fixture.submit("version")
    let model = ReviewModel()
    model.connect(runtime)
    let presentation = try #require(model.selection.presentation)
    model.setPresented(true, for: presentation)
    model.prepareRule(presentation)
    #expect(model.ruleDraft == nil)
    model.setEndVisible(true, for: presentation)
    model.prepareRule(presentation)
    let draft = try #require(model.ruleDraft)
    #expect(model.canApprove(presentation) == false)
    try model.saveRule(draft, regex: nil, thisSession: false)
    #expect(try fixture.result(seed.receipt).state == .pending)
    let rule = try #require(model.rules.first)
    #expect(model.savedRulesByRequest[seed.result.id]?.id == rule.id)
    model.revealRule(rule.id)
    #expect(model.settingsTab == .rules)
    #expect(model.expandedRuleID == rule.id)
    let firstReveal = model.ruleRevealGeneration
    model.revealRule(rule.id)
    #expect(model.expandedRuleID == rule.id)
    #expect(model.ruleRevealGeneration != firstReveal)
    model.stopReviewing()
    await runtime.beginShutdown().value

    let reopened = try fixture.start()
    let approved = try fixture.submit("version")
    #expect(approved.result.state == .approved)
    await reopened.broker.waitForActiveExecution()
    let completed = try fixture.result(approved.receipt)
    #expect(completed.state == .succeeded)
    guard case .execution(let execution) = completed.completion else {
        Issue.record("Expected an execution result")
        return
    }
    #expect(execution.stdout == "version [REDACTED]\n")
    try reopened.broker.revokeRule(rule)
    #expect(try fixture.submit("version").result.state == .pending)
    await reopened.beginShutdown().value

    let finalRuntime = try fixture.start()
    #expect(try fixture.submit("version").result.state == .pending)
    await finalRuntime.beginShutdown().value
}

@Test(.timeLimit(.minutes(1)))
@MainActor
func socketUpdatesReviewAndOnlyTheReviewedRequestRuns() async throws {
    let fixture = try RuntimeFixture()
    defer { fixture.remove() }
    let runtime = try fixture.start()
    var changes = runtime.changes.makeAsyncIterator()
    let model = ReviewModel()
    model.connect(runtime)
    try fixture.bind(using: runtime)
    let bindingChanged = try #require(await changes.next())
    #expect(bindingChanged == .bindingsChanged)
    model.receive(bindingChanged)
    #expect(model.bindings.map(\.id) == ["fixture"])

    let first = try fixture.submit("reviewed")
    let firstChange = try #require(await changes.next())
    #expect(firstChange == .submitted(first.result.id))
    model.receive(firstChange)
    let presentation = try #require(model.selection.presentation)
    #expect(model.selected?.id == first.result.id)
    #expect(try fixture.result(first.receipt).state == .pending)
    model.setPresented(true, for: presentation)
    #expect(model.approve(presentation) == nil)
    model.setEndVisible(true, for: presentation)

    let second = try fixture.submit("unreviewed")
    model.receive(try #require(await changes.next()))
    #expect(try runtime.store.beginScore(first.result.id) == 1)
    model.receive(try #require(await changes.next()))
    #expect(model.queue.map(\.id) == [second.result.id, first.result.id])
    #expect(model.selection.presentation == presentation)

    let execution = try #require(model.approve(presentation))
    #expect(model.approve(presentation) == nil)
    await execution.value
    for _ in 0 ..< 3 { model.receive(try #require(await changes.next())) }
    let succeeded = try fixture.result(first.receipt)
    #expect(succeeded.state == .succeeded)
    if case .execution(let output) = succeeded.completion {
        #expect(output.stdout == "reviewed [REDACTED]\n")
    } else {
        Issue.record("Expected an execution result")
    }
    #expect(model.latestActivity?.result == succeeded)
    #expect(model.queue.map(\.id) == [second.result.id])
    #expect(model.approve(presentation) == nil)
    #expect(try fixture.result(second.receipt).state == .pending)
    let next = try #require(model.selection.presentation)
    model.setPresented(true, for: next)
    model.showLatestResult()
    #expect(model.presentedResult?.result == succeeded)
    model.prepareDenial(next)
    #expect(model.denialDraft == nil)
    model.closeResult()
    #expect(model.selection.presentation == next)
    model.setEndVisible(true, for: next)
    #expect(model.canApprove(next))
    #expect(try runtime.broker.removeBinding("fixture"))
    #expect(model.approve(next) == nil)
    model.receive(try #require(await changes.next()))
    #expect(!model.canApprove(next))
    #expect(try fixture.result(second.receipt).state == .pending)
    model.prepareDenial(next)
    let draft = try #require(model.denialDraft)
    #expect(draft.id == second.result.id)
    #expect(draft.request.arguments == ["unreviewed"])
    #expect(draft.suggestedReason == "This binding was removed. Please resubmit with a current binding.")
    try model.deny(draft, reason: "Changed after review")
    model.receive(try #require(await changes.next()))
    #expect(try fixture.result(second.receipt).completion == .denied(reason: "Changed after review"))
    #expect(model.queue.isEmpty)
    await runtime.beginShutdown().value
}

@Test(.timeLimit(.minutes(1)))
func startupLockPrecedesRecoveryAndStartDoesNotReplayApprovalsOrClaims() async throws {
    let fixture = try RuntimeFixture()
    defer { fixture.remove() }
    let runtime = try fixture.start()
    try fixture.bind(using: runtime)
    let claimed = try fixture.submit("claimed")
    let approved = try fixture.submit("approved")
    let claimedReview = try #require(try runtime.store.request(claimed.result.id)?.request)
    let approvedReview = try #require(try runtime.store.request(approved.result.id)?.request)
    #expect(try runtime.store.approve(claimedReview))
    _ = try #require(try runtime.store.claim(claimedReview))
    #expect(try runtime.store.approve(approvedReview))

    #expect(throws: SocketTransportError.endpointInUse) {
        _ = try fixture.start()
    }
    #expect(try fixture.result(claimed.receipt).state == .running)
    await runtime.beginShutdown().value

    let restarted = try fixture.start()
    #expect(try fixture.result(claimed.receipt).state == .outcomeUnknown)
    #expect(try fixture.result(approved.receipt).state == .pending)
    #expect(try restarted.store.queue().map(\.id) == [approved.result.id])
    #expect(try fixture.result(claimed.receipt).completion == .outcomeUnknown)
    await restarted.beginShutdown().value
}

@Test(.timeLimit(.minutes(1)))
@MainActor
func normalShutdownFinishesTheRunningCommandBeforeAllowingRestart() async throws {
    let fixture = try RuntimeFixture()
    defer { fixture.remove() }
    let runtime = try fixture.start()
    let started = fixture.paths.directory.appendingPathComponent("started")
    let allowExit = fixture.paths.directory.appendingPathComponent("allow-exit")
    defer { try? Data().write(to: allowExit) }
    try fixture.bind(using: runtime, script: """
        #!/bin/sh
        if [ "$1" = slow ]; then
            : > started
            while [ ! -e allow-exit ]; do /bin/sleep 0.02; done
        fi
        printf '%s\\n' "$1"

        """)
    let running = try fixture.submit("slow")
    let queued = try fixture.submit("queued")
    let pending = try fixture.submit("pending")
    let runningReview = try #require(try runtime.store.request(running.result.id)?.request)
    let queuedReview = try #require(try runtime.store.request(queued.result.id)?.request)
    let pendingReview = try #require(try runtime.store.request(pending.result.id)?.request)
    let activeExecution = Task { try await runtime.broker.approveAndExecute(runningReview) }
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !FileManager.default.fileExists(atPath: started.path), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(FileManager.default.fileExists(atPath: started.path))
    let queuedExecution = Task { try await runtime.broker.approveAndExecute(queuedReview) }
    let queuedDeadline = ContinuousClock.now.advanced(by: .seconds(5))
    while try fixture.result(queued.receipt).state != .approved, ContinuousClock.now < queuedDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(try fixture.result(queued.receipt).state == .approved)

    let model = ReviewModel()
    model.connect(runtime)
    let presentation = try #require(model.selection.presentation)
    model.setPresented(true, for: presentation)
    model.setEndVisible(true, for: presentation)
    model.prepareDenial(presentation)
    let draft = try #require(model.denialDraft)
    model.stopReviewing()
    let shutdown = runtime.beginShutdown()
    try model.deny(draft, reason: "Too late")
    #expect(model.approve(presentation) == nil)
    #expect(try await runtime.broker.approveAndExecute(pendingReview) == nil)
    #expect(throws: SocketTransportError.endpointInUse) {
        _ = try fixture.start()
    }
    #expect(try fixture.result(running.receipt).state == .running)
    #expect(try fixture.result(queued.receipt).state == .approved)
    #expect(try fixture.result(pending.receipt).state == .pending)
    try Data().write(to: allowExit)
    await shutdown.value
    #expect(try await activeExecution.value?.state == .succeeded)
    #expect(try await queuedExecution.value?.state == .approved)

    let restarted = try fixture.start()
    #expect(try fixture.result(running.receipt).state == .succeeded)
    #expect(try fixture.result(queued.receipt).state == .pending)
    #expect(try restarted.store.queue().map(\.id) == [queued.result.id, pending.result.id])
    #expect(try fixture.result(pending.receipt).state == .pending)
    await restarted.beginShutdown().value
}

struct RuntimeFixture {
    let paths: StagefrightPaths
    let keychain: SecKeychain
    let client: UnixSocketClient

    init() throws {
        self.paths = StagefrightPaths(directory: URL(fileURLWithPath: "/tmp/sf-\(UUID())", isDirectory: true))
        try paths.prepare()
        var fixtureKeychain: SecKeychain?
        let password = UUID().uuidString
        let status = SecKeychainCreate(
            paths.directory.appendingPathComponent("qa.keychain-db").path,
            UInt32(password.utf8.count), password, false, nil, &fixtureKeychain
        )
        try #require(status == errSecSuccess)
        self.keychain = try #require(fixtureKeychain)
        self.client = UnixSocketClient(socketURL: paths.socket)
    }

    func start(terminalLauncher: TerminalLauncher? = nil) throws -> StagefrightRuntime {
        try StagefrightRuntime(environment: [
            "STAGEFRIGHT_STATE_DIR": paths.directory.path,
            "STAGEFRIGHT_QA": "1",
        ], terminalLauncher: terminalLauncher)
    }

    func remove() {
        #expect(SecKeychainDelete(keychain) == errSecSuccess)
        try? FileManager.default.removeItem(at: paths.directory)
    }

    func bind(
        using runtime: StagefrightRuntime,
        script: String = "#!/bin/sh\nprintf '%s %s\\n' \"$1\" \"$FIXTURE_TOKEN\"\n",
        attached: [String] = []
    ) throws {
        let file = paths.directory.appendingPathComponent("run")
        try Data(script.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        try runtime.broker.saveBinding(id: "fixture", executable: file.path, environmentVariable: "FIXTURE_TOKEN",
                                       token: "synthetic-token-for-app-tests", description: "Local runtime fixture",
                                       attachedExecutables: attached)
    }

    func submit(_ argument: String, command: String? = nil, directory: String? = nil,
                interactive: Bool? = nil) throws -> (result: RequestResult, receipt: String) {
        let receipt = try RequestReceipt.generate()
        let request = SubmitRequest(
            binding: "fixture",
            command: command,
            arguments: [argument],
            directory: directory ?? paths.directory.path,
            reason: "Run an isolated fixture",
            receipt: receipt,
            interactive: interactive
        )
        return (try call(.submit(request)), receipt)
    }

    func result(_ receipt: String) throws -> RequestResult { try call(.result(receipt: receipt)) }

    private func call(_ request: IPCRequest) throws -> RequestResult {
        switch try client.request(request) {
        case .success(let result): result
        case .catalog: throw RequestStoreError.corruptStorage
        case .failure(let failure): throw failure
        }
    }
}
#endif

@Test func clientAndAppCanResolveSameExplicitStateDirectory() throws {
    let paths = try StagefrightPaths.configured(environment: ["STAGEFRIGHT_STATE_DIR": "/tmp/stagefright-test"])
    #expect(paths.socket.path == "/tmp/stagefright-test/control.sock")
    #expect(try StagefrightPaths.configured(environment: [:]) == .currentUser)
    #expect(throws: StagefrightPathError.invalidStateDirectory) {
        _ = try StagefrightPaths.configured(environment: ["STAGEFRIGHT_STATE_DIR": "relative"])
    }
}

@Test func attachedCommandsNeedAnAbsolutePathAndTheirOwnFileName() {
    #expect(attachmentError("tofu", executable: "/opt/gh", attached: []) == "Attach a command by its absolute path.")
    #expect(attachmentError("/usr/local/bin/gh", executable: "/opt/homebrew/bin/gh", attached: [])
        == "Each command in a binding needs a different file name.")
    #expect(attachmentError("/opt/tofu/tofu", executable: "/opt/gh", attached: ["/usr/bin/tofu"])
        == "Each command in a binding needs a different file name.")
    #expect(attachmentError("/opt/tofu/tofu", executable: "/opt/gh", attached: ["/usr/bin/terraform"]) == nil)
}
