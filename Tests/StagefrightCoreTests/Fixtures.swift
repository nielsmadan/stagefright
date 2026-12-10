import Darwin
import Foundation
import StagefrightCore
import Testing

struct TestFixture {
    let paths: StagefrightPaths

    init() throws {
        var path = Array("/tmp/stagefright-test.XXXXXX".utf8CString)
        let directory = try path.withUnsafeMutableBufferPointer { path in
            String(cString: try #require(mkdtemp(path.baseAddress)))
        }
        paths = StagefrightPaths(directory: URL(fileURLWithPath: directory, isDirectory: true))
    }

    func store() throws -> RequestStore {
        try RequestStore(databaseURL: paths.database, clock: { Date(timeIntervalSince1970: 1) })
    }

    func remove() {
        try? FileManager.default.removeItem(at: paths.directory)
    }
}

func sampleBinding(executable: String = "/usr/bin/true") -> BindingDefinition {
    BindingDefinition(
        id: "demo",
        executable: executable,
        executableSHA256: String(repeating: "a", count: 64),
        credential: CredentialBinding(keychainAccount: "demo-token", environmentVariable: "DEMO_TOKEN")
    )
}

let sampleDirectoryIdentity = WorkingDirectoryIdentity(device: 16, inode: 23)
let sampleDirectoryInspection = DirectoryInspection(identity: sampleDirectoryIdentity, effectivePath: "/private/tmp")

extension RequestStore {
    func reviewed(_ id: UUID) throws -> RequestSnapshot {
        try #require(try request(id)?.request)
    }
}

func sampleSubmission(
    binding: String = "demo",
    arguments: [String] = ["describe", "café", ""],
    directory: String = "/tmp",
    reason: String = "Inspect the fixture",
    receipt: String = "",
    codexThreadID: UUID? = nil
) throws -> SubmitRequest {
    SubmitRequest(
        binding: binding,
        arguments: arguments,
        directory: directory,
        reason: reason,
        receipt: receipt.isEmpty ? try RequestReceipt.generate() : receipt,
        codexThreadID: codexThreadID
    )
}
