import Foundation
import Synchronization
import Testing
@testable import StagefrightCore

private final class FixtureRuleAuthority: ApprovalRuleAuthority {
    private let entries = Mutex<[UUID: Data]>([:])

    func grant(_ rule: ApprovalRule) throws {
        let fingerprint = try rule.fingerprint()
        entries.withLock { $0[rule.id] = fingerprint }
    }

    func revoke(_ rule: ApprovalRule) {
        entries.withLock { $0[rule.id] = nil }
    }

    func permits(_ rule: ApprovalRule) throws -> Bool {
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
