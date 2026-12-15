import Darwin
import Foundation
import Security
@testable import StagefrightBroker
import StagefrightCore
import Synchronization
import Testing

@Test func explicitlyScopedKeychainRoundTripsRotatesAndDeletesTokens() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try StagefrightPaths(directory: directory).prepare()
    defer { try? FileManager.default.removeItem(at: directory) }
    let keychain = try isolatedKeychain(in: directory, name: "broker")
    defer { #expect(SecKeychainDelete(keychain) == errSecSuccess) }
    let peer = try isolatedKeychain(in: directory, name: "peer")
    defer { #expect(SecKeychainDelete(peer) == errSecSuccess) }
    let credentials = KeychainCredentials(keychain: keychain)
    let otherCredentials = KeychainCredentials(keychain: peer)
    let fixture = try BrokerFixture(directory: directory, credentials: credentials)
    let path = try fixture.executable(body: #"printf '%s\n' "$STAGEFRIGHT_TEST_TOKEN""#)
    let v1 = try fixture.bind(path)
    let account1 = v1.definition.credential.keychainAccount
    #expect(try credentials.token(account: account1) == fixture.canary)
    try otherCredentials.add("peer-fixture-token", account: account1)
    #expect(try credentials.token(account: account1) == fixture.canary)
    let (stale, _) = try fixture.submit()

    let replacement = "replacement-synthetic-token"
    let v2 = try fixture.broker.saveBinding(
        id: fixture.bindingID, executable: path, environmentVariable: fixture.variable, token: replacement
    )
    let account2 = v2.definition.credential.keychainAccount
    #expect(v2.revision > v1.revision)
    #expect(account2 != account1)
    #expect(try credentials.token(account: account1) == nil)
    #expect(try otherCredentials.token(account: account1) == "peer-fixture-token")
    #expect(try credentials.token(account: account2) == replacement)

    await #expect(throws: RequestStoreError.bindingChanged) {
        try await fixture.broker.approveAndExecute(fixture.reviewed(stale.id))
    }
    #expect(try fixture.store.request(stale.id)?.state == .pending)
    let (current, receipt) = try fixture.submit()
    let result = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(current.id)))
    #expect(result.state == .succeeded)
    #expect(try execution(from: result).stdout == "[REDACTED]\n")
    #expect(try fixture.store.result(receipt: receipt) == result)

    let (retired, _) = try fixture.submit()
    #expect(try fixture.broker.removeBinding(fixture.bindingID))
    #expect(try fixture.store.bindings().isEmpty)
    #expect(try credentials.token(account: account2) == nil)
    await #expect(throws: RequestStoreError.bindingChanged) {
        try await fixture.broker.approveAndExecute(fixture.reviewed(retired.id))
    }
    #expect(try fixture.store.request(retired.id)?.state == .pending)

    for file in [fixture.paths.database, fixture.directory.appendingPathComponent("requests.sqlite3-wal")] {
        let bytes = try Data(contentsOf: file)
        #expect(bytes.range(of: Data(fixture.canary.utf8)) == nil)
        #expect(bytes.range(of: Data(replacement.utf8)) == nil)
    }
}

@Test func bindingEditsWithoutATokenCopyItToTheNewRevision() throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    let first = try fixture.bind("/usr/bin/true")
    let unedited = try fixture.broker.saveBinding(
        id: fixture.bindingID, executable: "/usr/bin/true", environmentVariable: fixture.variable
    )
    #expect(unedited == first)
    let updated = try fixture.broker.saveBinding(
        id: fixture.bindingID, executable: "/usr/bin/true", environmentVariable: "REVIEWED_TOKEN"
    )
    #expect(updated.revision > first.revision)
    #expect(updated.definition.credential.environmentVariable == "REVIEWED_TOKEN")
    #expect(try fixture.credentials.token(account: first.definition.credential.keychainAccount) == nil)
    #expect(try fixture.credentials.token(account: updated.definition.credential.keychainAccount) == fixture.canary)
}

@Test func aNewBindingRequiresATokenAndCannotOverrideTheChildPath() throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    #expect(throws: CredentialBrokerError.credentialRequired) {
        try fixture.broker.saveBinding(id: fixture.bindingID, executable: "/usr/bin/true", environmentVariable: fixture.variable)
    }
    #expect(throws: CredentialBrokerError.reservedEnvironmentVariable) {
        try fixture.broker.saveBinding(
            id: fixture.bindingID, executable: "/usr/bin/true", environmentVariable: "PATH", token: fixture.canary
        )
    }
    #expect(throws: CredentialBrokerError.invalidCredential) {
        try fixture.broker.saveBinding(
            id: fixture.bindingID, executable: "/usr/bin/true", environmentVariable: fixture.variable, token: "nul\u{0}"
        )
    }
    #expect(try fixture.store.bindings().isEmpty)
}

@Test func missingKeychainItemPreventsProcessLaunch() async throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    let binding = try fixture.bind("/usr/bin/true")
    let (request, _) = try fixture.submit()
    try fixture.credentials.remove(account: binding.definition.credential.keychainAccount)
    let result = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(request.id)))
    #expect(result.state == .failed)
    #expect(try execution(from: result).termination ==
        .notStarted(message: CredentialBrokerError.credentialRequired.localizedDescription))
}

@Test func changedExecutableContentAndChangedDirectoryIdentityDoNotLaunch() async throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    let path = try fixture.executable(body: "printf 'old executable'")
    try fixture.bind(path)
    let (oldExecutable, _) = try fixture.submit()
    _ = try fixture.executable(body: "printf 'new executable'")
    let executableResult = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(oldExecutable.id)))
    #expect(try execution(from: executableResult).termination ==
        .notStarted(message: CredentialBrokerError.executableChanged.localizedDescription))

    let cwd = fixture.directory.appendingPathComponent("cwd")
    try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: false)
    try fixture.bind(path)
    let (oldDirectory, _) = try fixture.submit(directory: cwd.path)
    try FileManager.default.moveItem(at: cwd, to: fixture.directory.appendingPathComponent("previous-cwd"))
    try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: false)
    let directoryResult = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(oldDirectory.id)))
    #expect(try execution(from: directoryResult).termination ==
        .notStarted(message: CredentialBrokerError.directoryChanged.localizedDescription))
}

@Test func reopeningRequiresFreshApprovalAndNeverReplaysAnInterruptedClaim() async throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    try fixture.bind(fixture.executable(body: #"printf '%s\n' "$1" >> executed.log"#))
    let (interrupted, _) = try fixture.submit(arguments: ["interrupted"])
    let (approved, _) = try fixture.submit(arguments: ["approved"])
    let (pending, _) = try fixture.submit(arguments: ["pending"])
    let reviewed = try fixture.reviewed(interrupted.id)
    #expect(try fixture.store.approve(reviewed))
    _ = try #require(try fixture.store.claim(reviewed))
    #expect(try fixture.store.approve(fixture.reviewed(approved.id)))

    let reopened = try RequestStore(databaseURL: fixture.paths.database)
    #expect(try reopened.recoverInterruptedExecutions() == 2)
    let broker = CredentialBroker(store: reopened, credentials: fixture.credentials)
    #expect(try reopened.request(interrupted.id)?.state == .outcomeUnknown)
    #expect(try reopened.queue().map(\.id) == [approved.id, pending.id])
    let newReview = try #require(try reopened.request(approved.id)?.request)
    #expect(try await broker.approveAndExecute(newReview)?.state == .succeeded)
    #expect(try reopened.request(pending.id)?.state == .pending)
    #expect(try String(contentsOf: fixture.directory.appendingPathComponent("executed.log"), encoding: .utf8) == "approved\n")
}

@Test func inspectedAliasRunsInTheShownDirectoryAndItsExactRetryPreservesTheOriginal() async throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    let target = fixture.directory.appendingPathComponent("physical")
    let alias = fixture.directory.appendingPathComponent("alias")
    let moved = fixture.directory.appendingPathComponent("moved")
    let files = FileManager.default
    try files.createDirectory(at: target, withIntermediateDirectories: false)
    try files.createSymbolicLink(at: alias, withDestinationURL: target)
    try fixture.bind(fixture.executable(body: "pwd -P"))
    let (first, _) = try fixture.submit(directory: alias.path)
    let reviewed = try fixture.reviewed(first.id)
    let physical = try #require(reviewed.effectiveDirectory)
    #expect(reviewed.directory == alias.path)
    #expect(reviewed.distinctSubmittedDirectory == alias.path)
    #expect(URL(fileURLWithPath: physical).lastPathComponent == target.lastPathComponent)
    let run = try #require(try await fixture.broker.approveAndExecute(reviewed))
    #expect(try execution(from: run).stdout == "\(physical)\n")

    let (second, receipt) = try fixture.submit(directory: alias.path)
    let previous = try fixture.reviewed(second.id)
    try files.moveItem(at: target, to: moved)
    try files.removeItem(at: alias)
    try files.createSymbolicLink(at: alias, withDestinationURL: moved)
    let replacement = try CredentialBroker.inspectDirectory(alias.path)
    #expect(replacement.identity == previous.workingDirectoryIdentity)
    #expect(URL(fileURLWithPath: replacement.effectivePath).lastPathComponent == moved.lastPathComponent)

    let service = RequestService(
        store: fixture.store,
        inspectExecutable: CredentialBroker.inspectExecutable,
        inspectDirectory: CredentialBroker.inspectDirectory
    )
    let retry = SubmitRequest(binding: fixture.bindingID, arguments: [], directory: alias.path,
                              reason: "Exercise the approved command", receipt: receipt)
    #expect(service.handle(.submit(retry)) == .success(second))
    #expect(try fixture.reviewed(second.id) == previous)
    let rejected = try #require(try await fixture.broker.approveAndExecute(previous))
    #expect(try execution(from: rejected).termination ==
        .notStarted(message: CredentialBrokerError.directoryChanged.localizedDescription))
}

@Test(arguments: [false, true])
func legacySnapshotWithoutAnEffectivePathRunsOnlyIfItsSubmittedPathIsPhysical(useAlias: Bool) async throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    let root = try CredentialBroker.inspectDirectory(fixture.directory.path).effectivePath
    let alias = fixture.directory.appendingPathComponent("legacy-alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.directory)
    try fixture.bind(fixture.executable(body: "printf 'legacy command'"))
    let path = useAlias ? alias.path : root
    let identity = try CredentialBroker.inspectDirectory(path).identity
    let submission = SubmitRequest(
        binding: fixture.bindingID, arguments: [], directory: path,
        reason: "Existing stored record", receipt: try RequestReceipt.generate()
    )
    let request = try fixture.store.submit(submission, workingDirectoryIdentity: identity)
    let reopened = try RequestStore(databaseURL: fixture.paths.database)
    let reviewed = try #require(try reopened.request(request.id)?.request)
    #expect(reviewed.effectiveDirectory == nil)
    #expect(reviewed.distinctSubmittedDirectory == path)
    let outcome = try #require(try await fixture.broker.approveAndExecute(reviewed))
    let captured = try execution(from: outcome)
    if useAlias {
        #expect(captured.termination == .notStarted(message: CredentialBrokerError.directoryChanged.localizedDescription))
    } else {
        #expect(captured.stdout == "legacy command")
    }
}

@Test func activeBindingIsCheckedAgainAfterRetrievingTheToken() async throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    try fixture.bind(fixture.executable(body: "printf 'stale command ran'"))
    let (request, _) = try fixture.submit()
    let reopened = try RequestStore(databaseURL: fixture.paths.database)
    let credentials = ReadOnlyFixtureCredential(value: fixture.canary) {
        _ = try reopened.removeBinding(fixture.bindingID)
    }
    let broker = CredentialBroker(store: fixture.store, credentials: credentials)
    let output = try #require(try await broker.approveAndExecute(fixture.reviewed(request.id)))
    #expect(try execution(from: output).termination ==
        .notStarted(message: CredentialBrokerError.bindingChanged.localizedDescription))
    #expect(try reopened.bindings().isEmpty)
}

@Test func timedGrantExpiresDuringCredentialLookup() async throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    let marker = fixture.directory.appendingPathComponent("started")
    let binding = try fixture.bind(fixture.executable(body: "touch started"))
    let keychain = try isolatedKeychain(in: fixture.directory, name: "grant")
    defer { #expect(SecKeychainDelete(keychain) == errSecSuccess) }
    let authority = KeychainCredentials(keychain: keychain)
    try authority.add(fixture.canary, account: binding.definition.credential.keychainAccount)
    let now = Mutex(Date())
    let store = try RequestStore(databaseURL: fixture.paths.database, ruleAuthority: authority, clock: { now.withLock { $0 } })
    let broker = CredentialBroker(store: store, credentials: ReadOnlyFixtureCredential(value: fixture.canary) {
        now.withLock { $0 += 60 }
    })
    let directory = try CredentialBroker.inspectDirectory(fixture.directory.path)
    let request = try SubmitRequest(binding: binding.id, arguments: [], directory: fixture.directory.path, reason: "Monitor",
                                    receipt: RequestReceipt.generate(), grantMode: .duration(seconds: 60),
                                    grantHandle: RequestReceipt.generate())
    let submitted = try store.submit(request, workingDirectoryIdentity: directory.identity, effectiveDirectory: directory.effectivePath)
    let reviewed = try #require(try store.request(submitted.id)?.request)
    let result = try #require(try await broker.grantAndExecute(reviewed))
    #expect(try execution(from: result).termination == .notStarted(message: "The temporary grant expired before launch."))
    #expect(!FileManager.default.fileExists(atPath: marker.path))
}

private struct ReadOnlyFixtureCredential: CredentialStorage {
    let value: String
    let beforeRead: @Sendable () throws -> Void

    func add(_: String, account _: String) throws { throw CredentialBrokerError.invalidCredential }
    func remove(account _: String) throws { throw CredentialBrokerError.invalidCredential }

    func token(account _: String) throws -> String? {
        try beforeRead()
        return value
    }
}

private func isolatedKeychain(in directory: URL, name: String) throws -> SecKeychain {
    let password = UUID().uuidString
    var keychain: SecKeychain?
    let status = SecKeychainCreate(
        directory.appendingPathComponent("\(name).keychain").path, UInt32(password.utf8.count), password, false, nil, &keychain
    )
    try #require(status == errSecSuccess)
    return try #require(keychain)
}

@Test func missingDescriptionRejectsNewBindingsAndInvalidEditsPreserveTheActiveToken() throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    #expect(throws: RequestStoreError.invalidBinding("Enter a description visible to agents.")) {
        try fixture.broker.saveBinding(id: fixture.bindingID, executable: "/usr/bin/true",
                                       environmentVariable: fixture.variable, token: fixture.canary)
    }
    let version = try fixture.bind("/usr/bin/true")
    #expect(throws: RequestStoreError.invalidBinding("Enter an agent-visible description within 2 KiB.")) {
        try fixture.broker.saveBinding(id: fixture.bindingID, executable: "/usr/bin/false",
                                       environmentVariable: fixture.variable, token: "replacement", description: "  ")
    }
    #expect(try fixture.store.binding(fixture.bindingID) == version)
    #expect(try fixture.credentials.token(account: version.definition.credential.keychainAccount) == fixture.canary)
}

@Test func descriptionEditsPreserveThePinnedExecutableUntilAnExplicitResave() async throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    let path = try fixture.executable(body: "printf first")
    let first = try fixture.bind(path)
    let (pending, _) = try fixture.submit()
    let original = try #require(try fixture.store.configuredBindings().first)
    let metadata = try fixture.broker.saveBinding(id: fixture.bindingID, executable: path, environmentVariable: fixture.variable,
                                                  description: "Updated permission guidance", editing: original)
    #expect(metadata == first)
    let result = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(pending.id)))
    #expect(try execution(from: result).stdout == "first")

    let updated = try #require(try fixture.store.configuredBindings().first)
    _ = try fixture.executable(body: "printf second")
    let stillPinned = try fixture.broker.saveBinding(id: fixture.bindingID, executable: path, environmentVariable: fixture.variable,
                                                     description: "Updated tool and guidance", editing: updated)
    #expect(stillPinned == first)
    let pinned = try #require(try fixture.store.configuredBindings().first)
    let replaced = try fixture.broker.saveBinding(id: fixture.bindingID, executable: path, environmentVariable: fixture.variable,
                                                  description: "Updated tool and guidance", editing: pinned)
    #expect(replaced.revision == first.revision + 1)
    #expect(try fixture.store.bindingPage(after: nil).bindings.map(\.description) == ["Updated tool and guidance"])
}
