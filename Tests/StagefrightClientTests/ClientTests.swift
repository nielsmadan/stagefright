import Foundation
import StagefrightCore
import Testing
@testable import StagefrightClient

@Test
func submitSeparatesClientOptionsFromExactArguments() throws {
    let arguments = ["", "a b", "--", "--binding", "cafe\u{301}", "line\nbreak", "$(still literal)"]
    let command = try Command(
        arguments: ["submit", "--binding", "echo", "--reason", "Inspect", "--"] + arguments,
        workingDirectory: "/project with spaces"
    )
    guard case .submit(let binding, let forwarded, let directory, let reason, let receipt) = command else {
        Issue.record("Expected a submission")
        return
    }
    #expect(binding == "echo")
    #expect(forwarded.map { Data($0.utf8) } == arguments.map { Data($0.utf8) })
    #expect(directory == "/project with spaces")
    #expect(reason == "Inspect")
    #expect(receipt == nil)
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
    let service = RequestService(store: store) {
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
    #expect(page["bindings"] as? [[String: String]] == [
        ["binding": "fixture", "command": "echo", "description": ""],
    ])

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
    let contents = Data(pre.utf8) + Data([0xff, 10]) + Data(repeating: 32, count: MCPServer.maximumLineBytes + 1)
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
