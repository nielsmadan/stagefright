import Foundation
@testable import StagefrightClient
import StagefrightCore
import Synchronization
import Testing

private let rejectingCommands: @Sendable (String) throws -> PinnedExecutable = { _ in throw RequestStoreError.commandNotExecutable }

@Test
func submitSeparatesClientOptionsFromExactArguments() throws {
    let arguments = ["", "a b", "--", "--binding", "cafe\u{301}", "line\nbreak", "$(still literal)"]
    let command = try Command(
        arguments: ["submit", "--binding", "echo", "--reason", "Inspect", "--"] + arguments,
        workingDirectory: "/project with spaces"
    )
    guard case .submit(let binding, let named, let forwarded, let directory, let reason, let receipt, _, _, _, let interactive) = command
    else {
        Issue.record("Expected a submission")
        return
    }
    #expect(binding == "echo")
    #expect(named == nil)
    #expect(forwarded.map { Data($0.utf8) } == arguments.map { Data($0.utf8) })
    #expect(directory == "/project with spaces")
    #expect(reason == "Inspect")
    #expect(receipt == nil)
    #expect(interactive == false)
}

@Test
func mcpProvidesDurableReceiptsAndAcceptsOnlyHostThreadMetadata() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sf-mcp-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let paths = StagefrightPaths(directory: directory)
    try paths.prepare()
    let store = try RequestStore(databaseURL: paths.database)
    try store.saveBinding(BindingDefinition(
        id: "fixture", executable: "/bin/echo", executableSHA256: String(repeating: "a", count: 64),
        credential: CredentialBinding(keychainAccount: "fixture", environmentVariable: "FIXTURE_TOKEN")
    ))
    let service = RequestService(store: store, inspectExecutable: rejectingCommands) {
        DirectoryInspection(identity: WorkingDirectoryIdentity(device: 1, inode: 2), effectivePath: $0)
    }
    let client = Client(send: service.handle)
    let thread = UUID()
    let route = ["HOME": "/test/user", "CODEX_HOME": "/test/profile"]
    var server = MCPServer(client: client, environment: route)
    let initialized = try response(&server, "initialize", params: initialization("codex-mcp-client"))
    #expect(initialized["protocolVersion"] as? String == "2025-06-18")
    let list = try response(&server, "tools/list")
    let tools = try #require(list["tools"] as? [[String: Any]])
    #expect(tools.compactMap { $0["name"] as? String } == ["submit", "result", "list_bindings"])

    let catalog = try response(&server, "tools/call", params: ["name": "list_bindings"])
    let page = try structured(catalog)
    let entries = try #require(page["bindings"] as? [[String: Any]])
    #expect(entries.count == 1)
    #expect(entries.first?["binding"] as? String == "fixture")
    #expect(entries.first?["command"] as? String == "echo")
    #expect(entries.first?["attachedCommands"] as? [String] == [])
    #expect(entries.first?["description"] as? String == "")

    let argv = ["", "cafe\u{301}", "line\nbreak", "--"]
    let token = try RequestReceipt.generate()
    let arguments: [String: Any] = [
        "binding": "fixture", "directory": "/work", "arguments": argv, "reason": "Human-readable reason", "receipt": token,
    ]
    let submitted = try response(&server, "tools/call", params: [
        "name": "submit", "arguments": arguments, "_meta": ["sessionId": thread.uuidString],
    ])
    let outcome = try structured(submitted)
    #expect(outcome["receipt"] as? String == token)
    #expect(outcome["state"] as? String == "pending")
    let id = try #require((outcome["id"] as? String).flatMap(UUID.init(uuidString:)))
    let record = try #require(try store.request(id))
    #expect(record.request.codexThreadID == thread)
    #expect(record.request.arguments.map { Data($0.utf8) } == argv.map { Data($0.utf8) })
    #expect(try store.codexNoticeDelivery(for: id) == .pending)

    let spoof = arguments.merging(["threadId": UUID().uuidString], uniquingKeysWith: { $1 })
    let rejected = try message(&server, "tools/call", params: ["name": "submit", "arguments": spoof])
    #expect((rejected["error"] as? [String: Any])?["code"] as? Int == -32602)
    let conflict = try message(&server, "tools/call", params: [
        "name": "submit", "arguments": arguments,
        "_meta": ["sessionId": UUID().uuidString, "threadId": thread.uuidString],
    ])
    #expect((conflict["error"] as? [String: Any])?["code"] as? Int == -32602)

    #expect(try store.deny(id, reason: "Reviewer-only reason"))
    let retry = try structured(try response(&server, "tools/call", params: [
        "name": "submit", "arguments": arguments, "_meta": ["threadId": thread.uuidString],
    ]))
    #expect(retry["id"] as? String == id.uuidString)
    #expect(retry["state"] as? String == "denied")
    #expect(retry["receipt"] as? String == token)

    var another = MCPServer(client: client, environment: route)
    _ = try response(&another, "initialize", params: initialization("different-host"))
    let lookup = try structured(try response(&another, "tools/call", params: [
        "name": "result", "arguments": ["receipt": token],
    ]))
    let completion = try #require(lookup["completion"] as? [String: Any])
    #expect((completion["denied"] as? [String: String])?["reason"] == "Reviewer-only reason")
    let invalidLookup = try response(&another, "tools/call", params: [
        "name": "result", "arguments": ["receipt": id.uuidString],
    ])
    #expect(invalidLookup["isError"] as? Bool == true)
    #expect((try structured(invalidLookup)["error"] as? [String: String])?["code"] == "requestNotFound")

    let otherArgs = arguments.merging(["receipt": try RequestReceipt.generate()], uniquingKeysWith: { $1 })
    let otherSubmit = try structured(try response(&another, "tools/call", params: [
        "name": "submit", "arguments": otherArgs, "_meta": ["sessionId": thread.uuidString],
    ]))
    let otherID = try #require((otherSubmit["id"] as? String).flatMap(UUID.init(uuidString:)))
    #expect(try store.request(otherID)?.request.codexThreadID == nil)
    #expect(try store.codexNoticeDelivery(for: otherID) == nil)
    #expect(try store.requests().map(\.id) == [id, otherID])
}

@Test
func mcpLineFramingRejectsAmbiguousJSONAndResynchronizes() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("sf-mcp-frames-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("input")
    let output = root.appendingPathComponent("output")
    let pre = """
        {"jsonrpc":"2.0","id":9,"method":"tools/list"}
        {"jsonrpc":"2.0","id":true,"method":"ping"}
        [{"jsonrpc":"2.0","id":8,"method":"ping"}]
        {"jsonrpc":"2.0","id":1,"id":2,"method":"ping"}
        {"jsonrpc":"2.0","id":3,"method":"ping",}
        {"jsonrpc":"2.0","method":"notifications/initialized"}

        """
    let post = "{\"jsonrpc\":\"2.0\",\"id\":\"after\",\"method\":\"ping\"}\r\n"
        + "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"ping\"}"
    let contents = Data(pre.utf8) + Data([0xFF, 10]) + Data(repeating: 32, count: MCPServer.maximumLineBytes + 1)
        + Data([10]) + Data(post.utf8)
    try contents.write(to: input)
    try Data().write(to: output)
    let reader = try FileHandle(forReadingFrom: input)
    let writer = try FileHandle(forWritingTo: output)
    defer {
        try? reader.close()
        try? writer.close()
    }
    var server = MCPServer(client: Client(send: { _ in
        Issue.record("Invalid protocol input reached IPC")
        return .failure(IPCFailure(code: .internalError, message: "Unexpected call"))
    }), environment: [:])
    try server.run(input: reader, output: writer)
    let lines = try String(contentsOf: output, encoding: .utf8).split(separator: "\n")
    let messages = try lines.map { line in
        try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }
    #expect(messages.count == 9)
    #expect(messages.compactMap { ($0["error"] as? [String: Any])?["code"] as? Int }
        == [-32002, -32600, -32600, -32700, -32700, -32700, -32700, -32700])
    #expect(messages.first { $0["id"] as? String == "after" }?["result"] as? [String: String] == [:])
}

private func initialization(_ name: String) -> [String: Any] {
    ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": name, "version": "fixture"]]
}

private func message(_ server: inout MCPServer, _ method: String, params: [String: Any] = [:]) throws -> [String: Any] {
    let data = try JSONSerialization.data(withJSONObject: [
        "jsonrpc": "2.0", "id": "request", "method": method, "params": params,
    ])
    let response = server.handle(data)
    return try #require(response)
}

private func response(_ server: inout MCPServer, _ method: String, params: [String: Any] = [:]) throws -> [String: Any] {
    try #require(try message(&server, method, params: params)["result"] as? [String: Any])
}

private func structured(_ response: [String: Any]) throws -> [String: Any] {
    try #require(response["structuredContent"] as? [String: Any])
}

@Test func discoveryAgainstAnOlderAppExplainsHowToUpgrade() {
    let client = Client { _ in
        .failure(IPCFailure(code: .malformedRequest, message: "Only submit and result are supported."))
    }
    let reply = client.listBindings(after: nil)
    #expect(reply.error?.code == "unsupportedMethod")
    #expect(reply.error?.message == "Open the updated Stagefright app to discover bindings.")
}

@Test func commandSubmissionAgainstAnOlderAppExplainsHowToUpgradeAndKeepsTheReceipt() throws {
    let client = Client { _ in
        .failure(IPCFailure(code: .malformedRequest, message: "The message contains unsupported fields."))
    }
    let receipt = try RequestReceipt.generate()
    let reply = client.submit(binding: nil, command: "tofu", arguments: [], directory: "/work", reason: "Plan", receipt: receipt)
    #expect(reply.error?.code == "unsupportedFeature")
    #expect(reply.error?.message == "Open the updated Stagefright app to run other commands.")
    #expect(reply.receipt == receipt)
}

@Test func submitAcceptsACommandWithOrWithoutABinding() throws {
    let automatic = try Command(arguments: ["submit", "--command", "tofu", "--reason", "Plan", "--", "plan"],
                                workingDirectory: "/work")
    #expect(automatic == .submit(binding: nil, command: "tofu", arguments: ["plan"], directory: "/work", reason: "Plan",
                                 receipt: nil))
    let explicit = try Command(arguments: ["submit", "--binding", "gh", "--command", "/opt/tofu", "--reason", "Plan"],
                               workingDirectory: "/work")
    #expect(explicit == .submit(binding: "gh", command: "/opt/tofu", arguments: [], directory: "/work", reason: "Plan",
                                receipt: nil))
    let missing = #expect(throws: (any Error).self) {
        try Command(arguments: ["submit", "--reason", "Plan"], workingDirectory: "/work")
    }
    #expect(missing?.localizedDescription == "Submit requires --reason and at least one of --binding and --command.")
}

@Test func interactiveRequestsAreDiscoverableAndForwardedWithoutGrant() throws {
    let command = try Command(
        arguments: [
            "submit",
            "--binding",
            "gh",
            "--reason",
            "Enter locally",
            "--interactive",
            "--",
            "secret",
            "set",
            "EXAMPLE",
            "--interactive",
        ],
        workingDirectory: "/work"
    )
    #expect(command == .submit(binding: "gh", command: nil, arguments: ["secret", "set", "EXAMPLE", "--interactive"],
                               directory: "/work", reason: "Enter locally", receipt: nil, interactive: true))
    let sent = Mutex<[SubmitRequest]>([])
    let client = Client { request in
        if case .submit(let submission) = request { sent.withLock { $0.append(submission) } }
        return .failure(IPCFailure(code: .unknownBinding, message: "Choose a binding."))
    }
    var server = MCPServer(client: client, environment: [:])
    _ = try response(&server, "initialize", params: initialization("test"))
    let reply = try response(&server, "tools/list")
    let tools = try #require(reply["tools"] as? [[String: Any]])
    let schema = try #require(tools.first?["inputSchema"] as? [String: Any])
    let properties = try #require(schema["properties"] as? [String: [String: Any]])
    #expect(properties["interactive"]?["type"] as? String == "boolean")
    let arguments: [String: Any] = ["binding": "gh", "arguments": ["secret", "set", "EXAMPLE"],
                                    "directory": "/work", "reason": "Enter locally", "interactive": true]
    _ = try response(&server, "tools/call", params: ["name": "submit", "arguments": arguments])
    let submission = try #require(sent.withLock { $0.first })
    #expect(submission.interactive == true)
    let invalid = try message(&server, "tools/call", params: ["name": "submit",
                                                              "arguments": arguments.merging(["interactive": 1], uniquingKeysWith: { $1 })])
    #expect((invalid["error"] as? [String: Any])?["code"] as? Int == -32602)
    let grant = client.submit(binding: "gh", arguments: [], directory: "/work", reason: "Enter locally", receipt: nil,
                              grantMode: .untilSuccess, interactive: true)
    #expect(grant.error?.code == "invalidRequest")
    #expect(sent.withLock { $0.count } == 1)
}

@Test func cliForwardsInteractiveModeAndOmitsOrdinaryMode() async throws {
    let directory = URL(fileURLWithPath: "/tmp/sf-cli-\(UUID())", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let paths = StagefrightPaths(directory: directory)
    try paths.prepare()
    let store = try RequestStore(databaseURL: paths.database)
    try store.saveBinding(BindingDefinition(id: "fixture", executable: "/bin/echo", executableSHA256: String(repeating: "a", count: 64),
                                            credential: CredentialBinding(
                                                keychainAccount: "fixture",
                                                environmentVariable: "FIXTURE_TOKEN"
                                            )))
    let service = RequestService(store: store, inspectExecutable: rejectingCommands) {
        DirectoryInspection(identity: WorkingDirectoryIdentity(device: 1, inode: 2), effectivePath: $0)
    }
    let submissions = Mutex<[SubmitRequest]>([])
    let server = try UnixSocketServer(socketURL: paths.socket) { request in
        if case .submit(let submission) = request { submissions.withLock { $0.append(submission) } }
        return service.handle(request)
    }
    for options in [["--interactive"], []] {
        let arguments = ["submit", "--binding", "fixture", "--reason", "Local fixture"] + options + ["--", "argument"]
        let output = Pipe()
        let status = StagefrightCommand.run(arguments: arguments, environment: ["STAGEFRIGHT_STATE_DIR": directory.path],
                                            workingDirectory: directory.path, output: output.fileHandleForWriting)
        try output.fileHandleForWriting.close()
        let reply = try #require(JSONSerialization.jsonObject(with: output.fileHandleForReading.readDataToEndOfFile()) as? [String: Any])
        let failure = (reply["error"] as? [String: Any])?["message"] as? String ?? ""
        #expect(status == 0, "\(failure)")
        #expect(reply["state"] as? String == "pending")
    }
    await server.stopAndWait()
    #expect(submissions.withLock { $0.map(\.interactive) } == [true, nil])
    let receipt = try RequestReceipt.generate()
    let explicitFalse = SubmitRequest(
        binding: "fixture",
        arguments: [],
        directory: directory.path,
        reason: "Fixture",
        receipt: receipt,
        interactive: false
    )
    let encoded = try JSONEncoder().encode(IPCRequest.submit(explicitFalse))
    let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    #expect(object["interactive"] == nil)
    #expect(try JSONDecoder().decode(IPCRequest.self, from: encoded) == .submit(explicitFalse))
    let providedFalse = try JSONSerialization.data(withJSONObject: object.merging(["interactive": false], uniquingKeysWith: { $1 }))
    #expect(try JSONDecoder().decode(IPCRequest.self, from: providedFalse) == .submit(explicitFalse))
}

@Test func mcpSubmitPassesTheCommandAndRequiresABindingOrCommand() throws {
    let sent = Mutex<[SubmitRequest]>([])
    let client = Client { request in
        if case .submit(let submission) = request { sent.withLock { $0.append(submission) } }
        return .failure(IPCFailure(code: .unknownBinding, message: "No binding covers this command."))
    }
    var server = MCPServer(client: client, environment: [:])
    _ = try response(&server, "initialize", params: initialization("different-host"))
    let base: [String: Any] = ["arguments": ["plan"], "directory": "/work", "reason": "Plan the stack"]

    _ = try response(&server, "tools/call", params: [
        "name": "submit", "arguments": base.merging(["command": "tofu", "binding": NSNull()], uniquingKeysWith: { $1 }),
    ])
    _ = try response(&server, "tools/call", params: [
        "name": "submit", "arguments": base.merging(["command": "/opt/tofu", "binding": "gh"], uniquingKeysWith: { $1 }),
    ])
    #expect(sent.withLock { $0.map { [$0.binding, $0.command] } } == [[nil, "tofu"], ["gh", "/opt/tofu"]])

    for invalid in [base, base.merging(["command": 7], uniquingKeysWith: { $1 })] {
        let rejected = try message(&server, "tools/call", params: ["name": "submit", "arguments": invalid])
        let error = try #require(rejected["error"] as? [String: Any])
        #expect(error["code"] as? Int == -32602)
        #expect(error["message"] as? String
            == "Supply a binding, a command or both, plus arguments, directory and reason, with an optional receipt.")
    }
    #expect(sent.withLock { $0.count } == 2)
}

@Test func grantRepliesKeepTheHandleStableAcrossSubmissionRecovery() throws {
    let store = Mutex<[SubmitRequest]>([])
    let id = UUID()
    let client = Client(send: { request in
        guard case .submit(let submission) = request else { throw RequestStoreError.corruptStorage }
        store.withLock { $0.append(submission) }
        let json = #"{"id":"\#(id.uuidString)","state":"pending"}"#
        return .success(try JSONDecoder().decode(RequestResult.self, from: Data(json.utf8)))
    })
    let token = try RequestReceipt.generate()
    let parameters: [String: Any] = ["binding": "work", "arguments": [], "reason": "Monitor", "directory": "/work",
                                     "receipt": token, "requestGrant": "6h"]
    var server = MCPServer(client: client, environment: [:])
    _ = try response(&server, "initialize", params: initialization("monitor"))
    func submit(_ args: [String: Any]) throws -> [String: Any] {
        try structured(response(&server, "tools/call", params: ["name": "submit", "arguments": args]))
    }
    let handle = try #require(try submit(parameters)["grantHandle"] as? String)
    #expect(RequestReceipt.isValid(handle))
    #expect(handle != token)
    #expect(try submit(parameters.merging(["grantKey": handle]) { _, new in new })["grantHandle"] as? String == handle)
    #expect(store.withLock { $0.first?.grantMode } == .duration(seconds: 21600))
    var retry = parameters
    retry.removeValue(forKey: "requestGrant")
    retry.removeValue(forKey: "receipt")
    retry["grantHandle"] = handle
    _ = try submit(retry)
    let forwarded = try #require(store.withLock { $0.last })
    #expect(forwarded.grantHandle == handle)
    #expect(forwarded.receipt != token)
}

@Test func transportFailureReturnsAnIndependentGrantHandleForReplay() throws {
    let receipt = try RequestReceipt.generate()
    let client = Client(send: { _ in throw SocketTransportError.timedOut })
    func attempt() -> ClientReply {
        client.submit(binding: "work", arguments: [], directory: "/work", reason: "Monitor", receipt: receipt, grantMode: .untilSuccess)
    }
    let first = attempt()
    #expect(first.receipt == receipt)
    #expect(first.error?.code == "unavailable")
    let handle = try #require(first.grantHandle)
    #expect(RequestReceipt.isValid(handle))
    #expect(handle != receipt)
    #expect(try #require(attempt().grantHandle) != handle)
}
