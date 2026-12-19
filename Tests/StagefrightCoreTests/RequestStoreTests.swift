import Foundation
@testable import StagefrightCore
import Synchronization
import Testing

@Test func versionedBindingsPreserveTheReviewedSnapshotAcrossReopen() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }

    let original = sampleBinding()
    let changed = sampleBinding(executable: "/usr/bin/false")
    let threadID = UUID()
    let request = try sampleSubmission(codexThreadID: threadID)
    let identity = WorkingDirectoryIdentity(device: 4, inode: 81)
    let initial: RequestResult
    let version: BindingVersion
    do {
        let store = try fixture.store()
        version = try store.saveBinding(original)
        initial = try store.submit(request, workingDirectoryIdentity: identity)
        let updated = try store.saveBinding(changed)
        #expect(updated.revision == version.revision + 1)
        #expect(try store.saveBinding(changed) == updated)
        #expect(try store.bindings() == [updated])
        #expect(try store.removeBinding(original.id))
    }

    let reopened = try fixture.store()
    #expect(try reopened.bindings().isEmpty)
    #expect(try reopened.submit(request, workingDirectoryIdentity: sampleDirectoryIdentity) == initial)
    let fresh = try sampleSubmission()
    #expect(throws: RequestStoreError.unknownBinding) { try reopened.submit(fresh, workingDirectoryIdentity: sampleDirectoryIdentity) }
    let snapshot = try #require(try reopened.request(initial.id)).request
    #expect(snapshot.binding == version)
    #expect(snapshot.arguments == request.arguments)
    #expect(snapshot.directory == request.directory)
    #expect(snapshot.reason == request.reason)
    #expect(snapshot.codexThreadID == threadID)
    #expect(snapshot.workingDirectoryIdentity == identity)

    let reactivated = try reopened.saveBinding(changed)
    let second = try reopened.submit(fresh, workingDirectoryIdentity: sampleDirectoryIdentity)
    #expect(reactivated.revision == version.revision + 2)
    #expect(try reopened.request(second.id)?.request.binding == reactivated)
}

@Test func receiptRetryIsScopedToTheExactPayload() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    try store.saveBinding(sampleBinding())
    let request = try sampleSubmission(arguments: ["\u{E9}"], directory: "/tmp/\u{E9}")
    let initial = try store.submit(request, workingDirectoryIdentity: sampleDirectoryIdentity)
    #expect(try store.submit(request, workingDirectoryIdentity: sampleDirectoryIdentity) == initial)

    let changedArgument = try sampleSubmission(arguments: ["e\u{301}"], directory: request.directory, receipt: request.receipt)
    let changedDirectory = try sampleSubmission(arguments: request.arguments, directory: "/tmp/e\u{301}", receipt: request.receipt)
    let changedReason = try sampleSubmission(
        arguments: request.arguments,
        directory: request.directory,
        reason: "Changed",
        receipt: request.receipt
    )
    let changedOrigin = try sampleSubmission(
        arguments: request.arguments,
        directory: request.directory,
        receipt: request.receipt,
        codexThreadID: UUID()
    )
    for changed in [changedArgument, changedDirectory, changedReason, changedOrigin] {
        #expect(throws: RequestStoreError.receiptConflict) { try store.submit(changed, workingDirectoryIdentity: sampleDirectoryIdentity) }
    }

    #expect(try store.queue().map(\.id) == [initial.id])
    let otherReceipt = try RequestReceipt.generate()
    #expect(throws: RequestStoreError.requestNotFound) { try store.result(receipt: otherReceipt) }
    #expect(throws: RequestStoreError.requestNotFound) { try store.result(receipt: initial.id.uuidString) }
}

@Test func receiptVerifierDoesNotWriteTheBearerTokenToSQLite() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let submission = try sampleSubmission()
    let result: RequestResult
    do {
        let store = try fixture.store()
        try store.saveBinding(sampleBinding())
        result = try store.submit(submission, workingDirectoryIdentity: sampleDirectoryIdentity)
    }
    let bearer = Data(submission.receipt.utf8)
    #expect(try Data(contentsOf: fixture.paths.database).range(of: bearer) == nil)
    #expect(try fixture.store().result(receipt: submission.receipt) == result)
}

@Test func freshDatabaseOpensSerializeWALAndSchemaBootstrap() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let databases = (0 ..< 16).map { fixture.paths.directory.appendingPathComponent("fresh-\($0).sqlite3") }
    let errors = Mutex<[String]>([])
    for url in databases {
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            do {
                let store = try RequestStore(databaseURL: url)
                try store.saveBinding(sampleBinding())
            } catch {
                errors.withLock { $0.append(String(describing: error)) }
            }
        }
    }
    #expect(errors.withLock { $0 }.isEmpty)
    for url in databases {
        #expect(try RequestStore(databaseURL: url).binding("demo")?.revision == 1)
    }
}

@Test func activeBindingsRequireCredentialMappingWhenSavedAndLoaded() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    let valid = sampleBinding()
    let invalid = [
        CredentialBinding(keychainAccount: "   ", environmentVariable: "TOKEN"),
        CredentialBinding(keychainAccount: "account", environmentVariable: "1TOKEN"),
        CredentialBinding(keychainAccount: "account", environmentVariable: "ACCESS=TOKEN"),
    ]
    for credential in invalid {
        let binding = BindingDefinition(
            id: valid.id, executable: valid.executable, executableSHA256: valid.executableSHA256,
            credential: credential
        )
        #expect(throws: RequestStoreError.invalidBinding("Use a nonempty Keychain account and a valid environment variable name.")) {
            try store.saveBinding(binding)
        }
    }
    #expect(try store.bindings().isEmpty)
    try store.saveBinding(valid)

    let database = try SQLiteDatabase.open(url: fixture.paths.database) { _ in }
    let fields = "{\"id\":\"demo\",\"executable\":\"/usr/bin/true\",\"executableSHA256\":\"\(valid.executableSHA256)\""
    for credential in ["", ",\"credential\":{\"keychainAccount\":\"\",\"environmentVariable\":\"TOKEN\"}"] {
        try database.write(
            "UPDATE binding_versions SET definition = ? WHERE id = 'demo'",
            [.blob(Data((fields + credential + "}").utf8))]
        )
        #expect(throws: RequestStoreError.corruptStorage) { try store.binding("demo") }
        #expect(throws: RequestStoreError.corruptStorage) { try store.bindings() }
        #expect(throws: RequestStoreError.corruptStorage) {
            try store.submit(sampleSubmission(), workingDirectoryIdentity: sampleDirectoryIdentity)
        }
    }
}

@Test func concurrentIdenticalSubmissionsCreateASingleRequest() async throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    try store.saveBinding(sampleBinding())
    let peer = try fixture.store()
    let submission = try sampleSubmission()
    let ids = try await withThrowingTaskGroup(of: UUID.self, returning: [UUID].self) { group in
        for attempt in 0 ..< 12 {
            let connection = attempt.isMultiple(of: 2) ? store : peer
            group.addTask { try connection.submit(submission, workingDirectoryIdentity: sampleDirectoryIdentity).id }
        }
        return try await group.reduce(into: []) { $0.append($1) }
    }
    let only = try #require(try store.queue().first).id
    #expect(Set(ids) == [only])
    #expect(try peer.queue().map(\.id) == [only])
}

@Test(arguments: [false, true])
func committedReceiptTakesPrecedenceOverFailedDirectoryInspection(conflicting: Bool) throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    try store.saveBinding(sampleBinding())
    let peer = try fixture.store()
    let entered = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    let response = Mutex<IPCResponse?>(nil)
    let submission = try sampleSubmission()
    let failure = RequestStoreError.invalidRequest("Directory no longer exists.")
    let paused = RequestService(store: store, inspectExecutable: rejectingCommands) { _ in
        entered.signal()
        _ = resume.wait(timeout: .now() + 5)
        throw failure
    }
    DispatchQueue.global().async {
        let result = paused.handle(.submit(submission))
        response.withLock { $0 = result }
        finished.signal()
    }
    defer { resume.signal() }
    try #require(entered.wait(timeout: .now() + 5) == .success)

    let other = conflicting ? try sampleSubmission(arguments: ["different"], receipt: submission.receipt) : submission
    let live = RequestService(store: peer, inspectExecutable: rejectingCommands) { _ in sampleDirectoryInspection }
    let committed = live.handle(.submit(other))
    guard case .success(let result) = committed else {
        Issue.record("Expected the concurrent submission to commit")
        return
    }
    #expect(try store.removeBinding("demo"))
    resume.signal()
    try #require(finished.wait(timeout: .now() + 5) == .success)
    let expected: IPCResponse = conflicting
        ? .failure(IPCFailure(code: .receiptConflict, message: RequestStoreError.receiptConflict.localizedDescription))
        : committed
    #expect(response.withLock { $0 } == expected)
    #expect(try store.request(result.id)?.request.workingDirectoryIdentity == sampleDirectoryIdentity)

    let retry = RequestService(store: peer, inspectExecutable: rejectingCommands) { _ in throw failure }
    #expect(retry.handle(.submit(other)) == committed)
}

@Test func approvalAndDenialCompeteForTheSamePendingRequest() async throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    try store.saveBinding(sampleBinding())
    let peer = try fixture.store()
    let submission = try sampleSubmission()
    let id = try store.submit(submission, workingDirectoryIdentity: sampleDirectoryIdentity).id
    let denial = "Use the read-only alternative."
    let reviewed = try store.reviewed(id)
    async let approval = store.approve(reviewed)
    async let rejection = peer.deny(id, reason: denial)
    let (approved, denied) = try await (approval, rejection)
    #expect(approved != denied)
    let result = try store.result(receipt: submission.receipt)
    #expect(result.state == (approved ? .approved : .denied))
    #expect(result.completion == (denied ? .denied(reason: denial) : nil))
    #expect(try store.queue().isEmpty)
}

@Test(arguments: [nil, "", " \n\t"] as [String?])
func denialWithoutCommentaryIsTerminalOverResultLookup(reason: String?) throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    try store.saveBinding(sampleBinding())
    let submission = try sampleSubmission()
    let id = try store.submit(submission, workingDirectoryIdentity: sampleDirectoryIdentity).id
    #expect(throws: RequestStoreError.invalidRequest("The denial reason exceeds the size limit or contains a NUL.")) {
        try store.deny(id, reason: "\u{0}")
    }
    #expect(try store.deny(id, reason: reason))
    let reopened = try fixture.store()
    let service = RequestService(store: reopened, inspectExecutable: rejectingCommands) { _ in throw RequestStoreError.corruptStorage }
    let response = service.handle(.result(receipt: submission.receipt))
    #expect(response == .success(RequestResult(id: id, state: .denied, completion: .denied(reason: nil))))
    let json = try JSONEncoder().encode(response)
    #expect(try JSONDecoder().decode(IPCResponse.self, from: json) == response)
    let payload: [String: [String: [String: String]]] = ["completion": ["denied": [:]]]
    let encoded = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
    let result = try #require(encoded["result"] as? [String: Any])
    #expect(result["completion"] as? [String: [String: String]] == payload["completion"])
}

@Test func anApprovedRequestHasOneClaimAndOneTerminalWrite() async throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    try store.saveBinding(sampleBinding())
    let peer = try fixture.store()
    let submission = try sampleSubmission()
    let request = try store.submit(submission, workingDirectoryIdentity: sampleDirectoryIdentity)
    let reviewed = try store.reviewed(request.id)
    #expect(try store.claim(reviewed) == nil)
    #expect(try store.approve(reviewed))

    async let one = store.claim(reviewed)
    async let two = peer.claim(reviewed)
    let claims = try await [one, two].compactMap(\.self)
    #expect(claims.count == 1)
    let claim = try #require(claims.first)
    #expect(claim.request.id == request.id)
    #expect(try peer.result(receipt: submission.receipt).state == .running)

    let outcome = ExecutionResult(termination: .exited(status: 0), stdout: "completed")
    #expect(try peer.finish(claim, with: outcome))
    #expect(try store.finish(claim, with: ExecutionResult(termination: .timedOut)) == false)
    let reopened = try fixture.store()
    let terminal = try reopened.result(receipt: submission.receipt)
    #expect(terminal.state == .succeeded)
    #expect(terminal.completion == .execution(outcome))
    #expect(try reopened.submit(submission, workingDirectoryIdentity: sampleDirectoryIdentity) == terminal)
}

private enum ReviewEdit: CaseIterable {
    case argumentBytes
    case directoryIdentity
    case bindingRevision
    case executionMode

    func apply(to database: SQLiteDatabase, id: UUID, revision: Int) throws {
        let row = SQLiteValue.text(id.uuidString)
        switch self {
        case .argumentBytes:
            try database.write(
                "UPDATE requests SET submission = CAST(json_set(CAST(submission AS TEXT), '$.arguments[0]', ?) AS BLOB) WHERE id = ?",
                [.text("cafe\u{301}"), row]
            )
        case .directoryIdentity:
            try database.write(
                """
                UPDATE requests SET submission = CAST(
                    json_set(CAST(submission AS TEXT), '$.directoryIdentity.inode', 24) AS BLOB
                ) WHERE id = ?
                """,
                [row]
            )
        case .bindingRevision:
            try database.write("UPDATE requests SET binding_revision = ? WHERE id = ?", [.integer(Int64(revision)), row])
        case .executionMode:
            try database.write(
                "UPDATE requests SET submission = CAST(json_set(CAST(submission AS TEXT), '$.interactive', json('true')) AS BLOB) WHERE id = ?",
                [row]
            )
        }
    }
}

@Test(arguments: ReviewEdit.allCases, [false, true])
private func changedCommandRequiresAnotherReview(edit: ReviewEdit, afterApproval: Bool) throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    try store.saveBinding(sampleBinding())
    let submission = try sampleSubmission(arguments: ["café"])
    let result = try store.submit(submission, workingDirectoryIdentity: sampleDirectoryIdentity, effectiveDirectory: "/private/tmp")
    let reviewed = try store.reviewed(result.id)
    if afterApproval {
        try #require(try store.approve(reviewed))
    }
    let revision = edit == .bindingRevision
        ? try store.saveBinding(sampleBinding(executable: "/usr/bin/false")).revision
        : reviewed.binding.revision
    let editor = try SQLiteDatabase.open(url: fixture.paths.database) { _ in }
    try edit.apply(to: editor, id: result.id, revision: revision)
    if afterApproval {
        #expect(throws: RequestStoreError.reviewChanged) { try store.claim(reviewed) }
    } else {
        #expect(throws: RequestStoreError.reviewChanged) { try store.approve(reviewed) }
    }
    #expect(try store.result(receipt: submission.receipt).state == .pending)
    let fresh = try store.reviewed(result.id)
    #expect(try store.approve(fresh))
    #expect(try store.claim(fresh)?.request == fresh)
}

@Test func restartMarksClaimsUnknownAndReturnsUnclaimedApprovalsToTheInbox() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let running = try sampleSubmission()
    let approved = try sampleSubmission()
    let pending = try sampleSubmission()
    let abandoned: ExecutionClaim
    let approvedID: UUID
    let pendingID: UUID
    do {
        let store = try fixture.store()
        try store.saveBinding(sampleBinding())
        let runningID = try store.submit(running, workingDirectoryIdentity: sampleDirectoryIdentity).id
        approvedID = try store.submit(approved, workingDirectoryIdentity: sampleDirectoryIdentity).id
        pendingID = try store.submit(pending, workingDirectoryIdentity: sampleDirectoryIdentity).id
        let reviewed = try store.reviewed(runningID)
        #expect(try store.approve(reviewed))
        #expect(try store.approve(store.reviewed(approvedID)))
        abandoned = try #require(try store.claim(reviewed))
        #expect(abandoned.request.id == runningID)
    }

    let reopened = try fixture.store()
    #expect(try reopened.recoverInterruptedExecutions() == 2)
    #expect(try reopened.recoverInterruptedExecutions() == 0)
    let recovered = try reopened.result(receipt: running.receipt)
    #expect(try reopened.latestReviewActivity()?.result == recovered)
    #expect(recovered.state == .outcomeUnknown)
    #expect(recovered.completion == .outcomeUnknown)
    #expect(try reopened.finish(abandoned, with: ExecutionResult(termination: .exited(status: 0))) == false)
    #expect(try reopened.queue().map(\.id) == [approvedID, pendingID])
    let reviewed = try reopened.reviewed(approvedID)
    #expect(try reopened.approve(reviewed))
    #expect(try reopened.claim(reviewed)?.request == reviewed)
}

@Test func losingTheOutcomeCanOnlyCompleteTheMatchingClaim() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    try store.saveBinding(sampleBinding())
    let request = try sampleSubmission()
    let submitted = try store.submit(request, workingDirectoryIdentity: sampleDirectoryIdentity)
    let reviewed = try store.reviewed(submitted.id)
    #expect(try store.approve(reviewed))
    let claim = try #require(try store.claim(reviewed))
    let otherClaim = ExecutionClaim(request: claim.request, claimID: UUID())
    #expect(try store.finishUnknown(otherClaim) == false)
    #expect(try store.result(receipt: request.receipt).state == .running)
    #expect(try store.finishUnknown(claim))
    #expect(try store.result(receipt: request.receipt).completion == .outcomeUnknown)
    #expect(try store.claim(reviewed) == nil)
}

@Test func startingABatchMovesPendingRequestsToTheTailInQueueOrder() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    try store.saveBinding(sampleBinding())
    let ids = try (0 ..< 10).map { _ in
        try store.submit(sampleSubmission(), workingDirectoryIdentity: sampleDirectoryIdentity).id
    }
    let expected = [ids[1], ids[2]] + Array(ids[4...]) + [ids[0], ids[3]]
    let attempts = try store.beginScores([ids[3], UUID(), ids[0], ids[3]])
    #expect(attempts.map(\.requestID) == [ids[0], ids[3]])
    #expect(attempts.map(\.revision) == [1, 1])
    #expect(try store.queue().map(\.id) == expected)
    #expect(try store.request(ids[0])?.score.isPending == true)
    #expect(try store.request(ids[3])?.score.isPending == true)

    let failure = ScoreCompletion.failed(message: "Fixture model error")
    let approve = ScoreCompletion.scored(RequestScore(risk: .low, recommendation: .approve))
    let first = try #require(attempts.first)
    let last = try #require(attempts.last)
    #expect(try store.finishScore(last.requestID, revision: last.revision, with: failure))
    #expect(try store.queue().map(\.id) == expected)
    #expect(try store.finishScore(first.requestID, revision: first.revision, with: approve))
    #expect(try store.queue().map(\.id) == expected)

    let reopened = try fixture.store()
    #expect(try reopened.queue().map(\.id) == expected)
    #expect(try reopened.request(ids[0])?.score.completion == approve)
    #expect(try reopened.request(ids[3])?.score.completion == failure)
}

@Test func scoresOnlyCompleteOnceForTheCurrentPendingRevision() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    try store.saveBinding(sampleBinding())
    let id = try store.submit(sampleSubmission(), workingDirectoryIdentity: sampleDirectoryIdentity).id
    let approve = ScoreCompletion.scored(RequestScore(risk: .low, recommendation: .approve))
    let deny = ScoreCompletion.scored(RequestScore(risk: .high, recommendation: .deny, denialReason: "Fixture risk"))
    let firstRevision = try #require(try store.beginScore(id))
    let latestRevision = try #require(try store.beginScore(id))
    #expect(latestRevision > firstRevision)
    #expect(try store.finishScore(id, revision: firstRevision, with: deny) == false)
    #expect(try store.finishScore(id, revision: latestRevision, with: approve))
    #expect(try store.finishScore(id, revision: latestRevision, with: deny) == false)
    #expect(try store.request(id)?.score.completion == approve)

    let ending = try #require(try store.beginScore(id))
    #expect(try store.deny(id, reason: "Human decision"))
    #expect(try store.finishScore(id, revision: ending, with: approve) == false)
    #expect(try store.beginScores([id]).isEmpty)
    #expect(try store.request(id)?.completion == .denied(reason: "Human decision"))
}

@Test func failedExecutionStoresBoundedUTF8AndItsFullExitStatus() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    try store.saveBinding(sampleBinding())
    let submission = try sampleSubmission()
    let request = try store.submit(submission, workingDirectoryIdentity: sampleDirectoryIdentity)
    let reviewed = try store.reviewed(request.id)
    #expect(try store.approve(reviewed))
    let claim = try #require(try store.claim(reviewed))

    let emoji = "🎭"
    let nearLimit = "x" + String(repeating: emoji, count: StagefrightLimits.outputBytes / 4 - 1)
    let execution = ExecutionResult(termination: .exited(status: 19), stdout: nearLimit + emoji, stderr: "detail")
    #expect(try store.finish(claim, with: execution))
    let response = try fixture.store().result(receipt: submission.receipt)
    #expect(response.state == .failed)
    guard case .execution(let stored) = response.completion else {
        Issue.record("Expected an execution result")
        return
    }
    #expect(stored.termination == .exited(status: 19))
    #expect(stored.stdout == nearLimit)
    #expect(stored.stdoutTruncated)
    #expect(stored.stderr == "detail")
}

@Test func migratedDescriptionsStaySeparateFromPendingRequestsAndCredentialRevisions() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let version: BindingVersion
    let snapshot: RequestSnapshot
    do {
        let store = try fixture.store()
        version = try store.saveBinding(sampleBinding())
        let pending = try store.submit(sampleSubmission(), workingDirectoryIdentity: sampleDirectoryIdentity)
        snapshot = try store.reviewed(pending.id)
        let database = try SQLiteDatabase.open(url: fixture.paths.database) { _ in }
        try database
            .execute(
                "DROP INDEX requests_grant_seeds; ALTER TABLE requests DROP COLUMN grant_seed_digest; DROP INDEX requests_grant_attempts; DROP TABLE approval_rules; ALTER TABLE requests DROP COLUMN approval_rule; ALTER TABLE active_bindings DROP COLUMN description; PRAGMA user_version=3;"
            )
    }
    let store = try fixture.store()
    #expect(try store.bindingPage(after: nil).bindings.map(\.description) == [""])
    try store.setDescription("Can list work projects", for: version)
    #expect(try store.bindingPage(after: nil).bindings.map(\.description) == ["Can list work projects"])
    #expect(try store.approve(snapshot))
    #expect(try store.claim(snapshot)?.request.binding == version)
    #expect(try store.removeBinding(version.id))
    #expect(try store.bindingPage(after: nil).bindings.isEmpty)
    #expect(throws: RequestStoreError.invalidBinding("The binding changed. Reopen it before editing its description.")) {
        try store.setDescription("stale", for: version)
    }
}

@Test func catalogPagesLetAgentsChooseBetweenCredentialsForTheSameCommand() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    let source = sampleBinding()
    let ids = (10 ... 29).map { "work-\($0)" }
    for id in ids.reversed() {
        let binding = BindingDefinition(id: id, executable: source.executable, executableSHA256: source.executableSHA256,
                                        credential: source.credential)
        try store.saveBinding(binding, description: "Access for \(id)")
    }
    let service = RequestService(store: store, inspectExecutable: rejectingCommands) { _ in sampleDirectoryInspection }
    let server = try UnixSocketServer(socketURL: fixture.paths.socket, handler: service.handle)
    defer { server.stop() }
    let client = UnixSocketClient(socketURL: fixture.paths.socket)
    guard case .catalog(let first) = try client.request(.listBindings(after: nil)),
          let cursor = first.nextCursor,
          case .catalog(let last) = try client.request(.listBindings(after: cursor)) else {
        Issue.record("Expected two binding catalog pages")
        return
    }
    let all = first.bindings + last.bindings
    #expect(all.map(\.binding) == ids)
    #expect(all.map(\.description) == ids.map { "Access for \($0)" })
    #expect(Set(all.map(\.command)) == ["true"])
    #expect(last.nextCursor == nil)
}
