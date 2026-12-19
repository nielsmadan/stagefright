import Foundation
@testable import StagefrightCore
import Synchronization
import Testing

private let tofu = PinnedExecutable(path: "/opt/tools/tofu", sha256: String(repeating: "b", count: 64))

private func githubBinding(_ id: String = "gh-work", attached: [PinnedExecutable] = [tofu]) -> BindingDefinition {
    BindingDefinition(
        id: id, executable: "/opt/gh/bin/gh", executableSHA256: String(repeating: "a", count: 64),
        credential: CredentialBinding(keychainAccount: "\(id)-token", environmentVariable: "GH_TOKEN"),
        attachedExecutables: attached
    )
}

private func submission(binding: String?, command: String?, receipt: String = "") throws -> SubmitRequest {
    SubmitRequest(
        binding: binding, command: command, arguments: ["apply"], directory: "/tmp", reason: "Deploy the stack",
        receipt: receipt.isEmpty ? try RequestReceipt.generate() : receipt
    )
}

@Test func automaticMatchPicksTheOneBindingThatCoversTheCommand() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    let version = try store.saveBinding(githubBinding())

    func snapshot(_ binding: String?, _ command: String?) throws -> RequestSnapshot {
        let result = try store.submit(submission(binding: binding, command: command),
                                      workingDirectoryIdentity: sampleDirectoryIdentity)
        return try store.reviewed(result.id)
    }

    let attached = try snapshot(nil, "tofu")
    #expect(attached.binding == version)
    #expect(attached.executable == tofu)
    #expect(attached.origin == .attached)

    let byPath = try snapshot(nil, "/opt/tools/tofu")
    #expect(byPath.executable == tofu)
    #expect(byPath.origin == .attached)

    let primary = try snapshot(nil, "gh")
    #expect(primary.executable == version.definition.primaryExecutable)
    #expect(primary.origin == .primary)

    let explicit = try snapshot("gh-work", nil)
    #expect(explicit.executable == version.definition.primaryExecutable)
    #expect(explicit.origin == .primary)

    #expect(try store.bindingPage(after: nil).bindings == [
        BindingSummary(binding: "gh-work", command: "gh", attachedCommands: ["tofu"], description: ""),
    ])
}

@Test func automaticMatchRejectsMissingAndAmbiguousCommands() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    try store.saveBinding(githubBinding())
    try store.saveBinding(githubBinding("gh-personal", attached: []))

    #expect(throws: RequestStoreError.ambiguousBinding(["gh-personal", "gh-work"])) {
        try store.submit(submission(binding: nil, command: "gh"), workingDirectoryIdentity: sampleDirectoryIdentity)
    }
    #expect(throws: RequestStoreError.noBindingForCommand) {
        try store.submit(submission(binding: nil, command: "terraform"), workingDirectoryIdentity: sampleDirectoryIdentity)
    }
    let chosen = try store.submit(submission(binding: nil, command: "tofu"), workingDirectoryIdentity: sampleDirectoryIdentity)
    #expect(try store.reviewed(chosen.id).binding.id == "gh-work")

    let service = RequestService(store: store, inspectExecutable: rejectingCommands) { _ in sampleDirectoryInspection }
    let ambiguous = service.handle(.submit(try submission(binding: nil, command: "gh")))
    #expect(failureCode(ambiguous) == .ambiguousBinding)
    if case .failure(let failure) = ambiguous {
        #expect(failure.message == "Several bindings cover this command. Name one of them: gh-personal, gh-work.")
    }
    #expect(failureCode(service.handle(.submit(try submission(binding: nil, command: "terraform")))) == .unknownBinding)
    #expect(service.handle(.submit(try submission(binding: nil, command: "/work/bin/missing")))
        == .failure(IPCFailure(code: .invalidRequest, message: "Select an existing, executable file for the command.")))
}

@Test func automaticMatchFollowsALinkToAnAttachedExecutable() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    let version = try store.saveBinding(githubBinding())
    let service = RequestService(store: store, inspectExecutable: { _ in tofu }) { _ in sampleDirectoryInspection }

    guard case .success(let result) = service.handle(.submit(try submission(binding: nil, command: "/work/bin/tofu"))) else {
        Issue.record("Expected a link to the attached executable to select its binding")
        return
    }
    let snapshot = try store.reviewed(result.id)
    #expect(snapshot.binding == version)
    #expect(snapshot.executable == tofu)
    #expect(snapshot.origin == .attached)
}

@Test func explicitCommandsOutsideTheBindingArePinnedAtSubmissionAndFlagged() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    let version = try store.saveBinding(githubBinding())
    let deploy = PinnedExecutable(path: "/private/tools/deploy", sha256: String(repeating: "c", count: 64))

    let requested = try store.submit(
        submission(binding: "gh-work", command: "/tools/deploy"), workingDirectoryIdentity: sampleDirectoryIdentity,
        inspectedCommand: CommandInspection(command: "/tools/deploy", executable: deploy)
    )
    let snapshot = try store.reviewed(requested.id)
    #expect(snapshot.binding == version)
    #expect(snapshot.executable == deploy)
    #expect(snapshot.origin == .agentChosen)
    #expect(snapshot.startedAs == nil)

    let viaLink = try store.submit(
        submission(binding: "gh-work", command: "/usr/local/bin/tofu-link"), workingDirectoryIdentity: sampleDirectoryIdentity,
        inspectedCommand: CommandInspection(command: "/usr/local/bin/tofu-link", executable: tofu)
    )
    let attached = try store.reviewed(viaLink.id)
    #expect(attached.origin == .attached)
    #expect(attached.startedAs == "tofu-link")

    let renamed = try store.submit(
        submission(binding: "gh-work", command: "/tools/release"), workingDirectoryIdentity: sampleDirectoryIdentity,
        inspectedCommand: CommandInspection(command: "/tools/release", executable: deploy)
    )
    #expect(try store.reviewed(renamed.id).startedAs == "release")

    #expect(throws: RequestStoreError.commandNotExecutable) {
        try store.submit(submission(binding: "gh-work", command: "/tools/deploy"), workingDirectoryIdentity: sampleDirectoryIdentity)
    }
    #expect(throws: RequestStoreError.invalidRequest("The inspected executable does not belong to this command.")) {
        try store.submit(
            submission(binding: "gh-work", command: "/tools/deploy"), workingDirectoryIdentity: sampleDirectoryIdentity,
            inspectedCommand: CommandInspection(command: "/tools/other", executable: deploy)
        )
    }
    #expect(throws: RequestStoreError.invalidRequest(
        "The binding does not cover this command. Give the absolute path of an executable to run it with this binding."
    )) {
        try store.submit(submission(binding: "gh-work", command: "deploy"), workingDirectoryIdentity: sampleDirectoryIdentity)
    }
    #expect(throws: RequestStoreError.invalidRequest("Name a binding, a command, or both.")) {
        try store.submit(submission(binding: nil, command: nil), workingDirectoryIdentity: sampleDirectoryIdentity)
    }
    #expect(throws: RequestStoreError.invalidRequest("Give the command as a file name or an absolute path.")) {
        try store.submit(submission(binding: "gh-work", command: "bin/deploy"), workingDirectoryIdentity: sampleDirectoryIdentity)
    }

    let inspected = Mutex<[String]>([])
    let service = RequestService(store: store, inspectExecutable: { path in
        inspected.withLock { $0.append(path) }
        return deploy
    }, inspectDirectory: { _ in sampleDirectoryInspection })
    guard case .success(let result) = service.handle(.submit(try submission(binding: "gh-work", command: "/tools/deploy"))) else {
        Issue.record("Expected the service to accept an agent-chosen executable")
        return
    }
    #expect(try store.reviewed(result.id).executable == deploy)
    _ = service.handle(.submit(try submission(binding: nil, command: "tofu")))
    #expect(inspected.withLock { $0 } == ["/tools/deploy"])
}

@Test func receiptRetriesMatchTheCommandAndHowTheBindingWasChosen() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    try store.saveBinding(githubBinding())

    let automatic = try submission(binding: nil, command: "tofu")
    let first = try store.submit(automatic, workingDirectoryIdentity: sampleDirectoryIdentity)
    #expect(try store.submit(automatic, workingDirectoryIdentity: sampleDirectoryIdentity) == first)
    #expect(try store.existingSubmission(automatic) == first)
    for conflicting in [
        try submission(binding: "gh-work", command: "tofu", receipt: automatic.receipt),
        try submission(binding: nil, command: "gh", receipt: automatic.receipt),
    ] {
        #expect(throws: RequestStoreError.receiptConflict) { try store.existingSubmission(conflicting) }
    }

    let explicit = try submission(binding: "gh-work", command: "tofu")
    let second = try store.submit(explicit, workingDirectoryIdentity: sampleDirectoryIdentity)
    #expect(try store.existingSubmission(explicit) == second)
    for conflicting in [
        try submission(binding: nil, command: "tofu", receipt: explicit.receipt),
        try submission(binding: "gh-work", command: nil, receipt: explicit.receipt),
    ] {
        #expect(throws: RequestStoreError.receiptConflict) { try store.existingSubmission(conflicting) }
    }
}

@Test func bindingsRejectAttachedCommandsThatCannotBeTargetedByName() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    let duplicate = PinnedExecutable(path: "/usr/local/bin/gh", sha256: String(repeating: "d", count: 64))
    #expect(throws: RequestStoreError.invalidBinding("Each command in a binding needs a different file name.")) {
        try store.saveBinding(githubBinding(attached: [duplicate]))
    }
    let many = (0 ... BindingDefinition.attachedExecutableLimit).map {
        PinnedExecutable(path: "/opt/tools/tool-\($0)", sha256: String(repeating: "e", count: 64))
    }
    let relative = PinnedExecutable(path: "tools/tofu", sha256: String(repeating: "e", count: 64))
    for attached in [many, [relative]] {
        #expect(throws: RequestStoreError.invalidBinding(
            "Attach at most \(BindingDefinition.attachedExecutableLimit) executables, each by absolute path with its lowercase SHA-256 digest."
        )) {
            try store.saveBinding(githubBinding(attached: attached))
        }
    }
}

@Test func requestsStoredBeforeCommandsRunTheBindingExecutableAndTheSchemaLocksOutOlderApps() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let version: BindingVersion
    let original = try sampleSubmission()
    let id: UUID
    do {
        let store = try fixture.store()
        version = try store.saveBinding(sampleBinding())
        id = try store.submit(original, workingDirectoryIdentity: sampleDirectoryIdentity).id
        let database = try SQLiteDatabase.open(url: fixture.paths.database) { _ in }
        let definition = try #require(try database.read("SELECT definition FROM binding_versions WHERE id = ?",
                                                        [.text(version.id)]) { $0.blob(0) }.first ?? nil)
        var legacyDefinition = try #require(try JSONSerialization.jsonObject(with: definition) as? [String: Any])
        legacyDefinition.removeValue(forKey: "attachedExecutables")
        try database.write("UPDATE binding_versions SET definition = ? WHERE id = ?",
                           [.blob(try JSONSerialization.data(withJSONObject: legacyDefinition)), .text(version.id)])
        let stored = try #require(try database.read("SELECT submission FROM requests WHERE id = ?",
                                                    [.text(id.uuidString)]) { $0.blob(0) }.first ?? nil)
        var legacy = try #require(try JSONSerialization.jsonObject(with: stored) as? [String: Any])
        for key in ["command", "automaticMatch", "executable", "origin"] {
            legacy.removeValue(forKey: key)
        }
        try database.write("UPDATE requests SET submission = ? WHERE id = ?",
                           [.blob(try JSONSerialization.data(withJSONObject: legacy)), .text(id.uuidString)])
        try database
            .execute(
                "DROP INDEX requests_grant_seeds; ALTER TABLE requests DROP COLUMN grant_seed_digest; DROP INDEX requests_grant_attempts; DROP TABLE approval_rules; ALTER TABLE requests DROP COLUMN approval_rule; PRAGMA user_version=4;"
            )
    }
    let store = try fixture.store()
    let snapshot = try store.reviewed(id)
    #expect(snapshot.binding == version)
    #expect(snapshot.executable == version.definition.primaryExecutable)
    #expect(snapshot.origin == .primary)
    #expect(snapshot.interactive == false)
    #expect(try store.existingSubmission(original)?.id == id)
    let database = try SQLiteDatabase.open(url: fixture.paths.database) { _ in }
    #expect(try database.read("PRAGMA user_version") { $0.integer(0) } == [8])

    try database.execute("PRAGMA user_version=9;")
    #expect(throws: RequestStoreError.unsupportedSchema(9)) { try fixture.store() }
}

@Test func catalogEntriesWithoutAttachedCommandsStillDecode() throws {
    let entry = #"{"binding":"gh","command":"gh","description":"GitHub"}"#
    #expect(try JSONDecoder().decode(BindingSummary.self, from: Data(entry.utf8))
        == BindingSummary(binding: "gh", command: "gh", attachedCommands: [], description: "GitHub"))
}

@Test func ipcCarriesAnOptionalBindingAndCommand() throws {
    let receipt = try RequestReceipt.generate()
    let json = #"{"version":1,"method":"submit","command":"tofu","arguments":["apply"],"directory":"/tmp","reason":"r","receipt":"\#(receipt)"}"#
    let decoded = try JSONDecoder().decode(IPCRequest.self, from: Data(json.utf8))
    guard case .submit(let request) = decoded else {
        Issue.record("Expected a submission")
        return
    }
    #expect(request.binding == nil)
    #expect(request.command == "tofu")
    let explicit = IPCRequest.submit(try submission(binding: "gh-work", command: "/tools/deploy"))
    #expect(try JSONDecoder().decode(IPCRequest.self, from: JSONEncoder().encode(explicit)) == explicit)
}
