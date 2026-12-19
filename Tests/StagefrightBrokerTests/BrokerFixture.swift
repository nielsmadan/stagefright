import Foundation
@testable import StagefrightBroker
import StagefrightCore
import Synchronization
import Testing

struct BrokerFixture {
    let paths: StagefrightPaths
    let store: RequestStore
    let credentials: any CredentialStorage
    let broker: CredentialBroker
    let canary = "synthetic-broker-token-🎭-823147"
    let variable = "STAGEFRIGHT_TEST_TOKEN"
    let bindingID = "fixture"

    init(
        directory: URL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
        credentials: any CredentialStorage = FixtureCredentials(),
        runner: RunnerConfiguration = RunnerConfiguration(),
        terminalLauncher: TerminalLauncher? = nil
    ) throws {
        self.paths = StagefrightPaths(directory: directory)
        try paths.prepare()
        self.store = try RequestStore(databaseURL: paths.database)
        self.credentials = credentials
        self.broker = CredentialBroker(store: store, credentials: credentials, runner: runner, terminalLauncher: terminalLauncher,
                                       terminalHandoffDirectory: paths.directory)
    }

    var directory: URL { paths.directory }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    func reviewed(_ id: UUID) throws -> RequestSnapshot {
        try #require(try store.request(id)?.request)
    }

    func executable(name: String = "command", folder: String? = nil, body: String, interpreter: String = "/bin/sh") throws -> String {
        let parent = folder.map { directory.appendingPathComponent($0) } ?? directory
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = parent.appendingPathComponent(name)
        try Data("#!\(interpreter)\n\(body)\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file.path
    }

    @discardableResult
    func bind(_ executable: String) throws -> BindingVersion {
        try broker.saveBinding(
            id: bindingID,
            executable: executable,
            environmentVariable: variable,
            token: canary,
            description: "Fixture command"
        )
    }

    func submit(
        binding: String? = "fixture",
        command: String? = nil,
        arguments: [String] = [],
        directory: String? = nil,
        interactive: Bool? = nil
    ) throws -> (RequestResult, String) {
        let receipt = try RequestReceipt.generate()
        let request = SubmitRequest(
            binding: binding,
            command: command,
            arguments: arguments,
            directory: directory ?? self.directory.path,
            reason: "Exercise the approved command",
            receipt: receipt, interactive: interactive
        )
        let service = RequestService(
            store: store, inspectExecutable: CredentialBroker.inspectExecutable,
            inspectDirectory: CredentialBroker.inspectDirectory
        )
        let result = service.handle(.submit(request))
        switch result {
        case .success(let request): return (request, receipt)
        case .catalog: throw RequestStoreError.corruptStorage
        case .failure(let failure): throw failure
        }
    }
}

final class FixtureCredentials: CredentialStorage {
    private let storage = Mutex<[String: String]>([:])

    func add(_ token: String, account: String) {
        storage.withLock { $0[account] = token }
    }

    func token(account: String) -> String? {
        storage.withLock { $0[account] }
    }

    func remove(account: String) {
        storage.withLock { _ = $0.removeValue(forKey: account) }
    }
}

func execution(from result: RequestResult) throws -> ExecutionResult {
    guard case .execution(let execution) = result.completion else {
        Issue.record("Expected an execution result")
        throw CredentialBrokerError.claimUnavailable
    }
    return execution
}
