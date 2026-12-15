import Darwin
import Foundation
@testable import StagefrightCore
import Testing

@Test func socketTransmitsRequestsButOnlyReturnsTheReceiptedResult() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    try store.saveBinding(sampleBinding())
    let service = RequestService(store: store, inspectExecutable: rejectingCommands) { directory in
        guard directory == "/tmp" else { throw RequestStoreError.invalidRequest("Fixture directory required.") }
        return sampleDirectoryInspection
    }
    let server = try UnixSocketServer(socketURL: fixture.paths.socket, handler: service.handle)
    defer { server.stop() }
    let client = UnixSocketClient(socketURL: fixture.paths.socket)
    let submission = try sampleSubmission(codexThreadID: UUID())

    guard case .success(let pending) = try client.request(.submit(submission)) else {
        Issue.record("Expected submission to succeed")
        return
    }
    #expect(pending.state == .pending)
    #expect(try store.request(pending.id)?.request.workingDirectoryIdentity == WorkingDirectoryIdentity(device: 16, inode: 23))
    #expect(try store.request(pending.id)?.request.effectiveDirectory == "/private/tmp")
    #expect(try client.request(.submit(submission)) == .success(pending))
    let wrong = try RequestReceipt.generate()
    #expect(try failureCode(client.request(.result(receipt: wrong))) == .requestNotFound)
    #expect(try failureCode(client.request(.result(receipt: pending.id.uuidString))) == .requestNotFound)

    let denial = "Declined after reviewing the fixture"
    #expect(try store.deny(pending.id, reason: denial))
    let wire = try exchange(
        #"{"version":1,"method":"result","receipt":"\#(submission.receipt)"}"#,
        socket: fixture.paths.socket
    )
    let object = try #require(try JSONSerialization.jsonObject(with: wire) as? [String: Any])
    let record = try #require(object["result"] as? [String: Any])
    #expect(Set(record.keys) == ["id", "state", "completion"])
    let response = try JSONDecoder().decode(IPCResponse.self, from: wire)
    #expect(try response == .success(store.result(receipt: submission.receipt)))
    #expect(try store.result(receipt: submission.receipt).completion == .denied(reason: denial))
}

@Test func socketCatalogReturnsOnlyThePublicBindingFields() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    try store.saveBinding(sampleBinding(), description: "Synthetic permission scope")
    let service = RequestService(store: store, inspectExecutable: rejectingCommands) { _ in sampleDirectoryInspection }
    let server = try UnixSocketServer(socketURL: fixture.paths.socket, handler: service.handle)
    defer { server.stop() }
    let data = try exchange(#"{"version":1,"method":"list_bindings"}"#, socket: fixture.paths.socket)
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? NSDictionary)
    let expected: NSDictionary = ["version": 1, "catalog": ["bindings": [
        ["binding": "demo", "command": "true", "attachedCommands": [String](), "description": "Synthetic permission scope"],
    ]]]
    #expect(object == expected)
}

@Test func socketRejectsUnsupportedMethodsFieldsTypesAndVersions() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    let service = RequestService(store: store, inspectExecutable: rejectingCommands) { _ in sampleDirectoryInspection }
    let server = try UnixSocketServer(socketURL: fixture.paths.socket, handler: service.handle)
    defer { server.stop() }
    let frames: [(String, IPCFailure.Code)] = [
        (#"{"version":1,"method":"list_bindings","extra":false}"#, .malformedRequest),
        (#"{"version":1,"method":"list_bindings","cursor":"bad cursor"}"#, .invalidRequest),
        (#"{"version":1,"method":"approve","receipt":"unused"}"#, .malformedRequest),
        (#"{"version":1,"method":"result","receipt":"unused","id":"extra"}"#, .malformedRequest),
        (#"{"version":1,"method":"result","receipt":23}"#, .malformedRequest),
        (
            #"{"version":1,"method":"submit","codexThreadId":"not-a-uuid","receipt":"unused","binding":"demo","arguments":[],"directory":"/tmp","reason":"test"}"#,
            .malformedRequest
        ),
        (#"{"version":2,"method":"result","receipt":"unused"}"#, .unsupportedVersion),
        (
            #"{"version":1,"method":"submit","callback":"fixture","receipt":"unused","binding":"demo","arguments":[],"directory":"/tmp","reason":"test"}"#,
            .malformedRequest
        ),
        (#"{"version":1,"method":"result","receipt"#, .malformedRequest),
    ]
    for (frame, expected) in frames {
        let payload = try exchange(frame, socket: fixture.paths.socket)
        let response = try JSONDecoder().decode(IPCResponse.self, from: payload)
        #expect(failureCode(response) == expected)
    }
    #expect(try store.queue().isEmpty)
}

@Test func socketBoundsFramesAndIdleReadsWithoutPoisoningTheEndpoint() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    let service = RequestService(store: store, inspectExecutable: rejectingCommands) { _ in sampleDirectoryInspection }
    let server = try UnixSocketServer(socketURL: fixture.paths.socket, timeout: 0.3, handler: service.handle)
    defer { server.stop() }
    let oversized = try RawSocket(fixture.paths.socket)
    var length = UInt32(StagefrightLimits.requestFrameBytes + 1).bigEndian
    try withUnsafeBytes(of: &length) { try oversized.send(Data($0)) }
    #expect(try oversized.nextByte() == nil)

    let incomplete = try RawSocket(fixture.paths.socket)
    try incomplete.send(Data([0, 0]))
    #expect(try incomplete.nextByte() == nil)

    let client = UnixSocketClient(socketURL: fixture.paths.socket)
    let receipt = String(repeating: "a", count: StagefrightLimits.requestFrameBytes)
    #expect(throws: SocketTransportError.self) { try client.request(.result(receipt: receipt)) }
    let validReceipt = try RequestReceipt.generate()
    #expect(try failureCode(client.request(.result(receipt: validReceipt))) == .requestNotFound)
}

@Test func socketOwnershipSerializesStartupAndRestartsAfterAStaleSocket() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    let service = RequestService(store: store, inspectExecutable: rejectingCommands) { _ in sampleDirectoryInspection }
    let address = try UnixSocketAddress(fixture.paths.socket)
    let stale = socket(AF_UNIX, SOCK_STREAM, 0)
    try #require(stale >= 0)
    let binding = address.withPointer { bind(stale, $0, $1) }
    close(stale)
    try #require(binding == 0)
    let recovered = try UnixSocketServer(socketURL: fixture.paths.socket, handler: service.handle)
    defer { recovered.stop() }
    var info = stat()
    #expect(lstat(fixture.paths.socket.path, &info) == 0)
    #expect(info.st_mode & 0o777 == 0o600)
    #expect(info.st_uid == geteuid())
    #expect(throws: SocketTransportError.endpointInUse) {
        try UnixSocketServer(socketURL: fixture.paths.socket, handler: service.handle)
    }
    recovered.stop()

    let restarted = try UnixSocketServer(socketURL: fixture.paths.socket, handler: service.handle)
    defer { restarted.stop() }
    let receipt = try RequestReceipt.generate()
    let client = UnixSocketClient(socketURL: fixture.paths.socket)
    #expect(try failureCode(client.request(.result(receipt: receipt))) == .requestNotFound)
}

@Test func socketDoesNotReplaceAnUnexpectedEndpointOrUseASharedDirectory() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let store = try fixture.store()
    let service = RequestService(store: store, inspectExecutable: rejectingCommands) { _ in sampleDirectoryInspection }
    let marker = Data("Keep this file".utf8)
    try marker.write(to: fixture.paths.socket)
    #expect(throws: StagefrightPathError.insecurePath(fixture.paths.socket.path)) {
        try UnixSocketServer(socketURL: fixture.paths.socket, handler: service.handle)
    }
    #expect(try Data(contentsOf: fixture.paths.socket) == marker)
    try FileManager.default.removeItem(at: fixture.paths.socket)

    try #require(chmod(fixture.paths.directory.path, 0o755) == 0)
    let path = fixture.paths.directory.path
    #expect(throws: StagefrightPathError.insecurePath(path)) {
        try UnixSocketServer(socketURL: fixture.paths.socket, handler: service.handle)
    }
    let receipt = try RequestReceipt.generate()
    #expect(throws: StagefrightPathError.insecurePath(path)) {
        try UnixSocketClient(socketURL: fixture.paths.socket).request(.result(receipt: receipt))
    }
}

private func exchange(_ json: String, socket: URL) throws -> Data {
    let peer = try RawSocket(socket)
    let payload = Data(json.utf8)
    var length = UInt32(payload.count).bigEndian
    try withUnsafeBytes(of: &length) { try peer.send(Data($0.prefix(2))) }
    try withUnsafeBytes(of: &length) { try peer.send(Data($0.suffix(2))) }
    try peer.send(payload)
    let header = try peer.readExactly(4)
    let size = header.reduce(0) { ($0 << 8) | Int($1) }
    try #require((1 ... StagefrightLimits.responseFrameBytes).contains(size))
    return try peer.readExactly(size)
}

private final class RawSocket {
    private let descriptor: Int32

    init(_ url: URL) throws {
        let address = try UnixSocketAddress(url)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(descriptor >= 0)
        do {
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            let size = socklen_t(MemoryLayout<timeval>.size)
            try #require(setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0)
            try #require(setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, size) == 0)
            try #require(address.withPointer { connect(descriptor, $0, $1) } == 0)
        } catch {
            close(descriptor)
            throw error
        }
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }

    func send(_ payload: Data) throws {
        let descriptor = descriptor
        try payload.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = Darwin.send(descriptor, bytes.baseAddress! + sent, bytes.count - sent, 0)
                try #require(count > 0)
                sent += count
            }
        }
    }

    func readExactly(_ count: Int) throws -> Data {
        var result = Data(count: count)
        let descriptor = descriptor
        try result.withUnsafeMutableBytes { bytes in
            var read = 0
            while read < count {
                let length = recv(descriptor, bytes.baseAddress! + read, count - read, 0)
                try #require(length > 0)
                read += length
            }
        }
        return result
    }

    func nextByte() throws -> UInt8? {
        var byte: UInt8 = 0
        let length = recv(descriptor, &byte, 1, 0)
        try #require(length >= 0)
        return length == 1 ? byte : nil
    }
}
