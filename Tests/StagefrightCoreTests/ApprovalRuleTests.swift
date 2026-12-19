import Foundation
@testable import StagefrightCore
import Synchronization
import Testing

private final class FixtureRuleAuthority: ApprovalRuleAuthority {
    private let entries = Mutex<[UUID: Data]>([:])

    let unavailable = Mutex(false)

    func grant(_ rule: ApprovalRule) throws {
        if unavailable.withLock({ $0 }) { throw RequestStoreError.corruptStorage }
        let fingerprint = try rule.fingerprint()
        entries.withLock { $0[rule.id] = fingerprint }
    }

    func revoke(_ rule: ApprovalRule) throws {
        if unavailable.withLock({ $0 }) { throw RequestStoreError.corruptStorage }
        entries.withLock { $0[rule.id] = nil }
    }

    func permits(_ rule: ApprovalRule) throws -> Bool {
        if unavailable.withLock({ $0 }) { throw RequestStoreError.corruptStorage }
        let fingerprint = try rule.fingerprint()
        return entries.withLock { $0[rule.id] == fingerprint }
    }
}

private extension RequestStore {
    func admit(_ request: SubmitRequest, workingDirectoryIdentity: WorkingDirectoryIdentity,
               effectiveDirectory: String? = nil) throws -> RequestResult {
        try submit(request, workingDirectoryIdentity: workingDirectoryIdentity, effectiveDirectory: effectiveDirectory,
                   onAutoApproval: { _, _ in })
    }
}

@Test func exactRulePreservesArgvAndCheckoutIdentityAcrossRestart() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let authority = FixtureRuleAuthority()
    let store = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: authority)
    try store.saveBinding(sampleBinding())
    let argv = ["café", "two words", "", "\n"]
    let reviewed = try store.admit(sampleSubmission(arguments: argv), workingDirectoryIdentity: sampleDirectoryIdentity)
    let snapshot = try store.reviewed(reviewed.id)
    try store.saveRule(for: snapshot, regex: nil, thisSession: false)
    let reopened = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: authority)
    #expect(try reopened.queue().map(\.id) == [reviewed.id])
    let matching = try reopened.admit(sampleSubmission(arguments: argv), workingDirectoryIdentity: sampleDirectoryIdentity)
    #expect(matching.state == .approved)
    let rule = try #require(try reopened.approvalRules().first)
    #expect(try reopened.request(matching.id)?.approvalRuleID == rule.id)
    for miss in [["cafe\u{301}", "two words", "", "\n"], ["café", "two", "words", "", "\n"], Array(argv.dropLast())] {
        #expect(try reopened.admit(sampleSubmission(arguments: miss), workingDirectoryIdentity: sampleDirectoryIdentity).state == .pending)
    }
    #expect(try reopened.admit(sampleSubmission(arguments: argv), workingDirectoryIdentity: .init(device: 16, inode: 24)).state == .pending)
    #expect(try reopened.admit(sampleSubmission(arguments: argv), workingDirectoryIdentity: sampleDirectoryIdentity,
                               effectiveDirectory: "/other").state == .pending)
    try reopened.revokeRule(rule)
    #expect(try reopened.request(matching.id)?.state == .pending)
    let awaitingReview = try reopened.reviewed(matching.id)
    #expect(try reopened.approve(awaitingReview))
    #expect(try reopened.claim(awaitingReview, ruleID: rule.id) == nil)
    #expect(try reopened.claim(awaitingReview)?.request == awaitingReview)
    #expect(try reopened.admit(sampleSubmission(arguments: argv), workingDirectoryIdentity: sampleDirectoryIdentity).state == .pending)
}

@Test func interactiveSubmissionRequiresFreshReviewEvenWithMatchingRule() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let authority = FixtureRuleAuthority()
    let store = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: authority)
    try store.saveBinding(sampleBinding())
    let arguments = ["secret", "set", "EXAMPLE"]
    let seed = try store.admit(sampleSubmission(arguments: arguments), workingDirectoryIdentity: sampleDirectoryIdentity)
    try store.saveRule(for: store.reviewed(seed.id), regex: nil, thisSession: false)
    let receipt = try RequestReceipt.generate()
    let submission = SubmitRequest(binding: "demo", arguments: arguments, directory: "/tmp", reason: "Local input",
                                   receipt: receipt, interactive: true)
    let submitted = try store.admit(submission, workingDirectoryIdentity: sampleDirectoryIdentity)
    #expect(submitted.state == .pending)

    let reopened = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: authority)
    let reviewed = try reopened.reviewed(submitted.id)
    #expect(reviewed.interactive)
    #expect(try reopened.admit(submission, workingDirectoryIdentity: sampleDirectoryIdentity).id == submitted.id)
    let changed = SubmitRequest(binding: "demo", arguments: arguments, directory: "/tmp", reason: "Local input",
                                receipt: receipt, interactive: false)
    #expect(throws: RequestStoreError.self) { try reopened.admit(changed, workingDirectoryIdentity: sampleDirectoryIdentity) }
    #expect(throws: RequestStoreError.self) { try reopened.saveRule(for: reviewed, regex: nil, thisSession: false) }
    let grant = SubmitRequest(binding: "demo", arguments: arguments, directory: "/tmp", reason: "Local input",
                              receipt: try RequestReceipt.generate(), grantMode: .untilSuccess,
                              grantHandle: try RequestReceipt.generate(), interactive: true)
    #expect(throws: RequestStoreError.self) { try reopened.admit(grant, workingDirectoryIdentity: sampleDirectoryIdentity) }
    #expect(try reopened.approve(reviewed))
    let claim = try #require(try reopened.claim(reviewed))
    #expect(claim.request == reviewed)
    #expect(try reopened.finish(claim, with: ExecutionResult(termination: .exited(status: 0), stdout: "private", stderr: "private")))
    #expect(try reopened.result(receipt: receipt).completion == .execution(ExecutionResult(
        termination: .exited(status: 0),
        outputCaptured: false
    )))
    #expect(try reopened.admit(sampleSubmission(arguments: arguments), workingDirectoryIdentity: sampleDirectoryIdentity)
        .state == .approved)
}

@Test func sessionRuleRequiresEnrolledKeyAndThreadForEachFreshSubmission() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let authority = FixtureRuleAuthority()
    let store = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: authority)
    try store.saveBinding(sampleBinding())
    let thread = UUID()
    let key = try RequestReceipt.generate()
    func submit(_ thread: UUID?, _ key: String?, _ argv: [String] = ["pr", "view", "12"]) throws -> RequestResult {
        try store.admit(SubmitRequest(binding: "demo", arguments: argv, directory: "/tmp", reason: "Test",
                                      receipt: RequestReceipt.generate(), codexThreadID: thread, sessionKey: key),
                        workingDirectoryIdentity: sampleDirectoryIdentity)
    }
    let source = try submit(thread, key)
    try store.saveRule(for: store.reviewed(source.id), regex: #"true pr view [0-9]+"#, thisSession: true)
    #expect(try submit(thread, key, ["pr", "view", "42"]).state == .approved)
    #expect(try submit(UUID(), key).state == .pending)
    #expect(try submit(thread, RequestReceipt.generate()).state == .pending)
    let unpaired = try submit(thread, nil)
    #expect(unpaired.state == .pending)
    #expect(throws: RequestStoreError.self) { try store.saveRule(for: store.reviewed(unpaired.id), regex: nil, thisSession: true) }
    #expect(try submit(nil, nil).state == .pending)
    #expect(try submit(thread, key, ["pr", "view", "42", "--extra"]).state == .pending)
    #expect(try submit(thread, key, ["pr view", "42"]).state == .pending)
    try store.saveBinding(sampleBinding(executable: "/other/true"))
    #expect(try submit(thread, key).state == .pending)
}

@Test func regexUsesTheWholeEscapedCommand() throws {
    let text = ApprovalRule.command(name: "gh", arguments: ["pr view", "", "\\x20", "a\nb", "é", "''"])
    #expect(text == #"gh pr\x20view '' \x5Cx20 a\x0Ab \xC3\xA9 \x27\x27"#)
    #expect(try ApprovalRule.regexMatches("g|gh", command: "gh"))
    #expect(try !ApprovalRule.regexMatches("gh", command: "gh extra"))
    #expect(throws: (any Error).self) { try ApprovalRule.regexMatches("[", command: "gh") }
}

@Test func concurrentReceiptRetriesScheduleOneClaim() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let authority = FixtureRuleAuthority()
    let store = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: authority)
    try store.saveBinding(sampleBinding())
    let source = try store.admit(sampleSubmission(), workingDirectoryIdentity: sampleDirectoryIdentity)
    try store.saveRule(for: store.reviewed(source.id), regex: nil, thisSession: false)
    let submission = try sampleSubmission()
    let dispatched = Mutex<[UUID]>([])
    let service = RequestService(store: store, onAutoApproval: { request, _ in dispatched.withLock { $0.append(request.id) } },
                                 inspectExecutable: rejectingCommands,
                                 inspectDirectory: { _ in DirectoryInspection(identity: sampleDirectoryIdentity, effectivePath: "/tmp") })
    DispatchQueue.concurrentPerform(iterations: 16) { _ in
        if case .success(let result) = service.handle(.submit(submission)) { #expect(result.state == .approved) }
        else { Issue.record("Expected an approved receipt.") }
    }
    let id = try store.result(receipt: submission.receipt).id
    #expect(dispatched.withLock { $0 } == [id])
    #expect(try store.recoverInterruptedExecutions() == 1)
    #expect(try store.result(receipt: submission.receipt).state == .pending)
    _ = service.handle(.submit(submission))
    #expect(dispatched.withLock { $0 } == [id])
}

@Test func reviewerKeyFileMustBePrivateAndMatchTheSubmittedFingerprint() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let file = fixture.paths.directory.appendingPathComponent("session.key")
    let key = try RequestReceipt.generate()
    let session = try #require(ApprovalSession(threadID: UUID(), key: key))
    try (key + "\n").write(to: file, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    #expect(try session.confirms(keyFile: file))
    let unrelated = try #require(ApprovalSession(threadID: session.threadID, key: RequestReceipt.generate()))
    #expect(try !unrelated.confirms(keyFile: file))
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
    #expect(throws: StagefrightPathError.self) { try session.confirms(keyFile: file) }
}

@Test func autoApprovedCommandCanFinishBeforeItsAdvisoryScore() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let authority = FixtureRuleAuthority()
    let store = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: authority)
    try store.saveBinding(sampleBinding())
    let source = try store.admit(sampleSubmission(), workingDirectoryIdentity: sampleDirectoryIdentity)
    try store.saveRule(for: store.reviewed(source.id), regex: nil, thisSession: false)
    store.setRuleAssessmentModel("fixture")
    let target = try store.admit(sampleSubmission(), workingDirectoryIdentity: sampleDirectoryIdentity)
    let rule = try #require(try store.approvalRules().first)
    let claim = try #require(try store.claim(store.reviewed(target.id), ruleID: rule.id))
    #expect(try store.finish(claim, with: ExecutionResult(termination: .exited(status: 0))))
    #expect(try store.unfinishedRuleAssessments().map(\.id) == [target.id])
    let attempt = try #require(try store.beginRuleAssessment(target.id, model: "fixture"))
    let assessment = ScoreCompletion.scored(RequestScore(risk: .low, recommendation: .approve))
    #expect(try store.finishScore(target.id, revision: attempt.revision, kind: .automatic, with: assessment))
    #expect(try store.request(target.id)?.automaticScore.completion == assessment)
    #expect(try store.request(target.id)?.state == .succeeded)
}

@Test func restoredRuleRowRequiresLiveGrantAndMatchingRetrySession() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: FixtureRuleAuthority())
    try store.saveBinding(sampleBinding())
    let thread = UUID()
    let receipt = try RequestReceipt.generate()
    func submission(_ key: String?) -> SubmitRequest {
        SubmitRequest(binding: "demo", arguments: ["--version"], directory: "/tmp", reason: "Test", receipt: receipt,
                      codexThreadID: thread, sessionKey: key)
    }
    let seed = try submission(RequestReceipt.generate())
    let original = try store.admit(seed, workingDirectoryIdentity: sampleDirectoryIdentity)
    #expect(throws: RequestStoreError.receiptConflict) { try store.existingSubmission(submission(nil)) }
    let reviewed = try store.reviewed(original.id)
    let first = try store.saveRule(for: reviewed, regex: nil, thisSession: false)
    let duplicate = try store.saveRule(for: reviewed, regex: nil, thisSession: false)
    #expect(duplicate.id == first.id)
    let rules = try store.approvalRules()
    #expect(rules.count == 1)
    let rule = try #require(rules.first)
    let db = try SQLiteDatabase.open(url: fixture.paths.database) { _ in }
    try db.execute("CREATE TEMP TABLE saved_rule AS SELECT * FROM approval_rules")
    try store.revokeRule(rule)
    try db.execute("INSERT INTO approval_rules SELECT * FROM saved_rule")
    let next = try sampleSubmission(arguments: ["--version"])
    #expect(try store.admit(next, workingDirectoryIdentity: sampleDirectoryIdentity).state == .pending)
}

@Test func shutdownOrAbsentExecutorKeepsMatchingRequestsInInbox() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: FixtureRuleAuthority())
    try store.saveBinding(sampleBinding())
    let source = try store.submit(sampleSubmission(), workingDirectoryIdentity: sampleDirectoryIdentity)
    try store.saveRule(for: store.reviewed(source.id), regex: nil, thisSession: false)
    #expect(try store.submit(sampleSubmission(), workingDirectoryIdentity: sampleDirectoryIdentity).state == .pending)
    store.stopAutoApprovals()
    #expect(try store.admit(sampleSubmission(), workingDirectoryIdentity: sampleDirectoryIdentity).state == .pending)
}

private func grantSubmission(_ mode: GrantMode?, handle: String, arguments: [String] = ["release"]) throws -> SubmitRequest {
    SubmitRequest(binding: "demo", arguments: arguments, directory: "/tmp", reason: "Release fixture",
                  receipt: try RequestReceipt.generate(), grantMode: mode, grantHandle: handle)
}

@Test func untilSuccessReservesOneAttemptAndClosesOnSuccess() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let authority = FixtureRuleAuthority()
    let store = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: authority)
    try store.saveBinding(sampleBinding())
    let handle = try RequestReceipt.generate()
    let source = try grantSubmission(.untilSuccess, handle: handle)
    let seed = try store.admit(source, workingDirectoryIdentity: sampleDirectoryIdentity)
    let rule = try store.grantAndApprove(store.reviewed(seed.id))
    #expect(try store.result(receipt: source.receipt).grantAccepted == true)
    let retry = try grantSubmission(nil, handle: handle)
    #expect(throws: RequestStoreError.self) { try store.admit(retry, workingDirectoryIdentity: sampleDirectoryIdentity) }
    let first = try #require(try store.claim(store.reviewed(seed.id), ruleID: rule.id))
    #expect(try store.permitsLaunch(rule, claim: first))
    #expect(try !authority.permits(rule))
    #expect(try store.finish(first, with: .init(termination: .exited(status: 1))))
    #expect(try authority.permits(rule))

    let reopened = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: authority)
    #expect(throws: RequestStoreError.self) {
        try reopened.admit(grantSubmission(nil, handle: handle, arguments: ["other"]), workingDirectoryIdentity: sampleDirectoryIdentity)
    }
    let next = try reopened.admit(retry, workingDirectoryIdentity: sampleDirectoryIdentity)
    #expect(try reopened.admit(retry, workingDirectoryIdentity: sampleDirectoryIdentity).id == next.id)
    let second = try #require(try reopened.claim(reopened.reviewed(next.id), ruleID: rule.id))
    #expect(try reopened.finish(second, with: .init(termination: .exited(status: 0))))
    #expect(try !authority.permits(rule))
    #expect(throws: RequestStoreError.self) {
        try reopened.admit(grantSubmission(nil, handle: handle), workingDirectoryIdentity: sampleDirectoryIdentity)
    }
}

@Test func timedGrantExpiresBeforeQueuedLaunchAndSurvivesEarlierSuccess() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let now = Mutex(Date(timeIntervalSince1970: 1000))
    let store = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: FixtureRuleAuthority(), clock: { now.withLock { $0 } })
    try store.saveBinding(sampleBinding())
    let handle = try RequestReceipt.generate()
    let seed = try store.admit(grantSubmission(.duration(seconds: 60), handle: handle), workingDirectoryIdentity: sampleDirectoryIdentity)
    let rule = try store.grantAndApprove(store.reviewed(seed.id))
    let claim = try #require(try store.claim(store.reviewed(seed.id), ruleID: rule.id))
    #expect(try store.finish(claim, with: .init(termination: .exited(status: 0))))
    let next = try store.admit(grantSubmission(nil, handle: handle), workingDirectoryIdentity: sampleDirectoryIdentity)
    #expect(next.state == .approved)
    now.withLock { $0 += 60 }
    #expect(throws: RequestStoreError.self) { try store.checkGrantExpiry(rule) }
    #expect(throws: RequestStoreError.reviewChanged) { try store.claim(store.reviewed(next.id), ruleID: rule.id) }
    #expect(try store.queue().map(\.id) == [next.id])
    #expect(throws: RequestStoreError.self) {
        try store.admit(grantSubmission(nil, handle: handle), workingDirectoryIdentity: sampleDirectoryIdentity)
    }
}

@Test(arguments: [true, false]) func interruptedOrRevokedGrantCannotRearm(revoke: Bool) throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let authority = FixtureRuleAuthority()
    let store = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: authority)
    try store.saveBinding(sampleBinding())
    let handle = try RequestReceipt.generate()
    let seed = try store.admit(grantSubmission(.untilSuccess, handle: handle), workingDirectoryIdentity: sampleDirectoryIdentity)
    let rule = try store.grantAndApprove(store.reviewed(seed.id))
    let claim = try #require(try store.claim(store.reviewed(seed.id), ruleID: rule.id))
    if revoke {
        try store.revokeRule(rule)
        #expect(try store.finish(claim, with: .init(termination: .exited(status: 1))))
    } else {
        let restarted = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: authority)
        #expect(try restarted.recoverInterruptedExecutions() == 1)
        #expect(try restarted.request(seed.id)?.state == .outcomeUnknown)
    }
    #expect(try !authority.permits(rule))
    #expect(throws: RequestStoreError.self) {
        try store.admit(grantSubmission(nil, handle: handle), workingDirectoryIdentity: sampleDirectoryIdentity)
    }
}

@Test func expiryAtThePreciseDeadlineAllowsReviewingTheSeedAgain() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let now = Mutex(Date(timeIntervalSinceReferenceDate: 819_000_000.000_000_1))
    let store = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: FixtureRuleAuthority(), clock: { now.withLock { $0 } })
    try store.saveBinding(sampleBinding())
    let handle = try RequestReceipt.generate()
    let source = try grantSubmission(.duration(seconds: 60), handle: handle)
    let seed = try store.admit(source, workingDirectoryIdentity: sampleDirectoryIdentity)
    let reviewed = try store.reviewed(seed.id)
    let original = try store.grantAndApprove(reviewed)
    now.withLock { $0 += 60 }
    #expect(throws: RequestStoreError.reviewChanged) { try store.claim(reviewed, ruleID: original.id) }
    #expect(try store.result(receipt: source.receipt) == seed)
    let replacement = try store.grantAndApprove(reviewed)
    let claim = try #require(try store.claim(reviewed, ruleID: replacement.id))
    #expect(try store.finish(claim, with: .init(termination: .exited(status: 0))))
    let result = try store.result(receipt: source.receipt)
    #expect(result.grantAccepted == true)
    #expect(try store.existingSubmission(source) == result)
    #expect(try store.request(seed.id)?.result == result)
    now.withLock { $0 += 60 }
    #expect(throws: RequestStoreError.invalidRequest("No active grant covers this attempt. Submit without the handle for fresh review.")) {
        try store.admit(grantSubmission(nil, handle: handle), workingDirectoryIdentity: sampleDirectoryIdentity)
    }
    #expect(try store.requests().map(\.id) == [seed.id])
}

@Test(arguments: [ExecutionTermination.timedOut, .signaled(signal: 9), .notStarted(message: "Pin changed")])
func abnormalTerminationRetiresUntilSuccess(_ termination: ExecutionTermination) throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: FixtureRuleAuthority())
    try store.saveBinding(sampleBinding())
    let handle = try RequestReceipt.generate()
    let seed = try store.admit(grantSubmission(.untilSuccess, handle: handle), workingDirectoryIdentity: sampleDirectoryIdentity)
    let reviewed = try store.reviewed(seed.id)
    let rule = try store.grantAndApprove(reviewed)
    let claim = try #require(try store.claim(reviewed, ruleID: rule.id))
    #expect(try store.finish(claim, with: .init(termination: termination)))
    #expect(try store.request(seed.id)?.state == .failed)
    #expect(try store.approvalRules().isEmpty)
}

@Test func authorityFailurePreservesTheResultAndCompletionEvent() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let authority = FixtureRuleAuthority()
    let events = Mutex<[RequestStoreChange]>([])
    let store = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: authority, onChange: { change in
        events.withLock { $0.append(change) }
    })
    try store.saveBinding(sampleBinding())
    let handle = try RequestReceipt.generate()
    let source = try grantSubmission(.untilSuccess, handle: handle)
    let seed = try store.admit(source, workingDirectoryIdentity: sampleDirectoryIdentity)
    let reviewed = try store.reviewed(seed.id)
    let rule = try store.grantAndApprove(reviewed)
    let claim = try #require(try store.claim(reviewed, ruleID: rule.id))
    authority.unavailable.withLock { $0 = true }
    #expect(try store.finish(claim, with: .init(termination: .exited(status: 7))))
    #expect(events.withLock { $0.suffix(2) } == [.rulesChanged, .stateChanged(seed.id)])
    #expect(try store.result(receipt: source.receipt).completion == .execution(.init(termination: .exited(status: 7))))
    #expect(try store.approvalRules().isEmpty)
}

@Test func unstartedSeedReturnsToReviewWithUnavailableKeychain() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let authority = FixtureRuleAuthority()
    let store = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: authority)
    try store.saveBinding(sampleBinding())
    let source = try grantSubmission(.duration(seconds: 600), handle: RequestReceipt.generate())
    let seed = try store.admit(source, workingDirectoryIdentity: sampleDirectoryIdentity)
    _ = try store.grantAndApprove(store.reviewed(seed.id))
    authority.unavailable.withLock { $0 = true }
    let restarted = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: authority)
    #expect(try restarted.recoverInterruptedExecutions() == 1)
    #expect(try restarted.result(receipt: source.receipt) == seed)
    #expect(try restarted.approvalRules().isEmpty)
}
