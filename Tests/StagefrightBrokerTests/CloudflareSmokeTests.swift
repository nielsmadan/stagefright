import Darwin
import Foundation
import Network
@testable import StagefrightBroker
import StagefrightCore
import Synchronization
import Testing

@Test(.enabled(if: installedCFPath != nil, "Requires the installed cf 1.0.0-rc.1 release."))
func realCloudflareClientUsesItsApprovedTokenAgainstLoopback() async throws {
    let executable = try #require(installedCFPath)
    let stub = try CloudflareStub()
    let fixture = try BrokerFixture(
        runner: RunnerConfiguration(timeout: .seconds(10), fixtureEnvironment: [
            "CLOUDFLARE_API_BASE_URL": "http://127.0.0.1:\(stub.port)/client/v4",
            "CF_SEND_TELEMETRY": "false",
            "WRANGLER_SEND_METRICS": "false",
        ])
    )
    defer { fixture.remove() }
    let preset = BindingPreset.cf
    try fixture.broker.saveBinding(
        id: preset.id, executable: executable, environmentVariable: preset.environmentVariable, token: stub.token,
        description: "Cloudflare loopback fixture"
    )
    let (versionRequest, _) = try fixture.submit(binding: preset.id, arguments: ["--version"])
    let version = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(versionRequest.id)))
    let versionOutput = try execution(from: version)
    try #require(version.state == .succeeded)
    try #require(versionOutput.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "1.0.0-rc.1")

    let (request, receipt) = try fixture.submit(binding: preset.id, arguments: ["accounts", "list"])
    let result = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(request.id)))
    let captured = try execution(from: result)
    #expect(captured.termination == .exited(status: 0))
    #expect(captured.stdout.contains("Loopback fixture account"))
    #expect(captured.stdout.contains("[REDACTED]"))
    #expect(try fixture.store.result(receipt: receipt) == result)
    let requestHead = try #require(stub.requests.withLock { $0.first })
    #expect(requestHead.hasPrefix("GET /client/v4/accounts"))
    #expect(requestHead.contains("authorization: bearer \(stub.token.lowercased())\r\n"))
}

private var installedCFPath: String? {
    let configured = getenv("STAGEFRIGHT_CF_1_RC1").map { String(cString: $0) }
    let mise = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/share/mise/installs/npm-cf/1.0.0-rc.1/node_modules/.bin/cf").path
    return [configured, mise].compactMap(\.self).first { $0.hasPrefix("/") && access($0, X_OK) == 0 }
}

private final class CloudflareStub: Sendable {
    let token = "stagefright-fixture-cf-001"
    let requests = Mutex<[String]>([])
    private let listener: NWListener
    private let queue = DispatchQueue(label: "Stagefright.CloudflareFixture")

    var port: UInt16 { listener.port!.rawValue }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        self.listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            connection.start(queue: queue)
            receive(connection, buffered: Data())
        }
        listener.start(queue: queue)
        try #require(ready.wait(timeout: .now() + 5) == .success)
        try #require(listener.port != nil)
    }

    deinit { listener.cancel() }

    private func receive(_ connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [self] data, _, ended, error in
            let bytes = buffered + (data ?? Data())
            if let delimiter = bytes.range(of: Data("\r\n\r\n".utf8)) {
                let headers = String(decoding: bytes[..<delimiter.upperBound], as: UTF8.self)
                let lines = headers.components(separatedBy: "\r\n")
                let normalized = ([lines[0]] + lines.dropFirst().map { $0.lowercased() }).joined(separator: "\r\n")
                requests.withLock { $0.append(normalized) }
                respond(connection)
            } else if ended || error != nil || bytes.count >= 32 * 1024 {
                connection.cancel()
            } else {
                receive(connection, buffered: bytes)
            }
        }
    }

    private func respond(_ connection: NWConnection) {
        let body = """
            {"success":true,"errors":[],"messages":[],"result":[{"id":"0123456789abcdef0123456789abcdef","name":"Loopback fixture account \(token)","type":"standard","settings":{"enforce_twofactor":false},"created_on":"2025-01-01T00:00:00Z"}],"result_info":{"count":1,"page":1,"per_page":20,"total_count":1,"total_pages":1}}
            """
        let headers = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data((headers + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
