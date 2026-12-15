import CryptoKit
import Foundation
@testable import StagefrightApp
import StagefrightCore
import Testing

#if DEBUG
@Test(
    .enabled(if: ProcessInfo.processInfo.environment["STAGEFRIGHT_RUN_CODEX_FIXTURE"] == "1",
             "Run just build first, then set STAGEFRIGHT_RUN_CODEX_FIXTURE=1."),
    .timeLimit(.minutes(1))
)
func packedHelperAndRealCodexUseTheSameIsolatedIdleThreads() async throws {
    let fixture = try RuntimeFixture()
    defer { fixture.remove() }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let machine = ProcessInfo.processInfo.environment
    let helper = machine["STAGEFRIGHT_FIXTURE_HELPER"].map { URL(fileURLWithPath: $0) }
        ?? root.appendingPathComponent("build/Stagefright.app/Contents/Helpers/stagefright")
    let script = root.appendingPathComponent("scripts/codex-fixture.mjs")
    let accountHome = FileManager.default.homeDirectoryForCurrentUser
    let codex = machine["STAGEFRIGHT_FIXTURE_CODEX"] ?? accountHome.appendingPathComponent(".local/bin/codex").path
    let node = machine["STAGEFRIGHT_FIXTURE_NODE"] ?? "/opt/homebrew/bin/node"
    for path in [codex, node, helper.path] {
        try #require(path.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: path), Comment(rawValue: path))
    }

    let state = try physicalFixtureDirectory(fixture.paths.directory)
    let home = state.appendingPathComponent("harness-home")
    let profile = state.appendingPathComponent("harness-profile")
    let native = home.appendingPathComponent(".local/bin/codex")
    try FileManager.default.createDirectory(at: native.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(at: native, withDestinationURL: URL(fileURLWithPath: codex))
    let environment = [
        "HOME": home.path, "CODEX_HOME": profile.path, "TMPDIR": state.path,
        "PATH": "/usr/bin:/bin", "TERM": "dumb", "USER": "stagefright-fixture",
        "STAGEFRIGHT_STATE_DIR": state.path, "STAGEFRIGHT_QA": "1",
    ]
    let queue = CodexQueue(environment: environment, accountHome: home.path)
    let registration = AgentRegistration(
        helper: helper,
        paths: StagefrightPaths(directory: state),
        home: home.path,
        environment: environment
    )
    let plan = try registration.previewInstall(.direct, harness: .codex)
    let planProblem = plan.summary.error?.message ?? plan.summary.changes.compactMap(\.error?.message).first ?? "Unapplicable preview"
    try #require(plan.summary.applicable, Comment(rawValue: planProblem))
    _ = try registration.apply(plan)

    let runtime = try StagefrightRuntime(environment: environment, codexQueue: queue)
    try fixture.bind(using: runtime)
    let help = try invokeHelper(helper, ["--help"], environment: environment)
    #expect(help.status == 0)
    #expect(String(decoding: help.output, as: UTF8.self).contains("stagefright submit"))
    let receiptCommand = try invokeHelper(helper, ["receipt"], environment: environment)
    #expect(receiptCommand.status == 0)
    let cliReceipt = String(decoding: receiptCommand.output, as: UTF8.self).trimmingCharacters(in: .newlines)
    #expect(RequestReceipt.isValid(cliReceipt))
    let cliArgv = ["", "cafe\u{301}", "--", "first\nsecond", "$(literal)", "\u{FFFD}"]
    let cliOptions = [
        "submit", "--binding", "fixture", "--reason", "CLI fixture", "--directory", fixture.paths.directory.path,
        "--receipt", cliReceipt, "--",
    ]
    let malformed = try invokeHelper(URL(fileURLWithPath: "/bin/sh"), [
        "-c", #"exec "$@" "$(printf '\377')" 2>&1"#, "stagefright-invalid-argument", helper.path,
    ] + cliOptions, environment: environment)
    #expect(malformed.status == 2)
    #expect(String(decoding: malformed.output, as: UTF8.self) == "stagefright: Argument 11 is not valid UTF-8.\n")
    #expect(try runtime.store.requests().isEmpty)

    let cliSubmission = cliOptions + cliArgv
    let cliReply = try helperJSON(helper, cliSubmission, environment: environment)
    #expect(cliReply["receipt"] as? String == cliReceipt)
    #expect(cliReply["state"] as? String == "pending")
    let cliID = try #require((cliReply["id"] as? String).flatMap(UUID.init(uuidString:)))
    let cliRecord = try #require(try runtime.store.request(cliID))
    #expect(cliRecord.request.arguments.map { Data($0.utf8) } == cliArgv.map { Data($0.utf8) })
    #expect(try runtime.store.deny(cliID))
    let cliRetry = try helperJSON(helper, cliSubmission, environment: environment)
    #expect(cliRetry["id"] as? String == cliID.uuidString)
    #expect(cliRetry["state"] as? String == "denied")

    let sessionKey = try RequestReceipt.generate()
    let sessionKeyFile = state.appendingPathComponent("session key")
    try #require(FileManager.default.createFile(atPath: sessionKeyFile.path, contents: Data((sessionKey + "\n").utf8),
                                                attributes: [.posixPermissions: 0o600]))
    let fingerprint = Data(SHA256.hash(data: Data(sessionKey.utf8)))
    let process = Process()
    process.executableURL = URL(fileURLWithPath: node)
    process.currentDirectoryURL = home
    process.environment = environment
    process.arguments = [script.path, codex, state.path, sessionKeyFile.path]
    let logURL = fixture.paths.directory.appendingPathComponent("codex-fixture.log")
    try Data().write(to: logURL)
    let log = try FileHandle(forWritingTo: logURL)
    defer {
        if process.isRunning { process.terminate() }
        try? log.close()
    }
    process.standardOutput = log
    process.standardError = log
    try process.run()
    let handoff = fixture.paths.directory.appendingPathComponent("handoff.json")
    let submissionDeadline = ContinuousClock.now.advanced(by: .seconds(18))
    while !FileManager.default.fileExists(atPath: handoff.path), process.isRunning, ContinuousClock.now < submissionDeadline {
        try await Task.sleep(for: .milliseconds(50))
    }
    let startupTrace = try String(contentsOf: logURL, encoding: .utf8)
    try #require(FileManager.default.fileExists(atPath: handoff.path), Comment(rawValue: startupTrace))
    let submissions = try JSONDecoder().decode([FixtureSubmission].self, from: Data(contentsOf: handoff))
    try #require(submissions.count == 2)
    for submission in submissions {
        let record = try #require(try runtime.store.request(submission.id))
        #expect(record.request.codexThreadID == submission.thread)
        #expect(record.request.arguments == [submission.action, "two words", "", "--literal"])
        #expect(record.state == .pending)
        #expect(try fixture.result(submission.receipt).state == .pending)
        switch submission.action {
        case "approve":
            let session = try #require(record.request.approvalSession)
            #expect(session.threadID == submission.thread)
            #expect(session.keyFingerprint == fingerprint)
            try runtime.store.saveRule(for: record.request, regex: nil, thisSession: true)
            #expect(try await runtime.broker.approveAndExecute(record.request)?.state == .succeeded)
        case "deny":
            #expect(try runtime.store.deny(submission.id, reason: "Reviewer said no."))
        default:
            Issue.record("Unexpected fixture request.")
        }
    }
    let deliveryDeadline = ContinuousClock.now.advanced(by: .seconds(32))
    while process.isRunning, ContinuousClock.now < deliveryDeadline { try await Task.sleep(for: .milliseconds(50)) }
    let trace = try String(contentsOf: logURL, encoding: .utf8)
    try #require(!process.isRunning, Comment(rawValue: trace))
    try #require(process.terminationStatus == 0, Comment(rawValue: trace))
    #expect(trace.contains("Verified two idle Codex threads"))
    #expect(trace.contains("Verified automatic approval after restarting Codex"))
    for submission in submissions { #expect(try runtime.store.codexNoticeDelivery(for: submission.id) == .queued) }
    let seed = try #require(submissions.first { $0.action == "approve" })
    let scopedHandoff = state.appendingPathComponent("scoped-handoff.json")
    let scoped = try JSONDecoder().decode([FixtureSubmission].self, from: Data(contentsOf: scopedHandoff))
    let resumed = try #require(scoped.first { $0.action == "resumed" })
    let outside = try #require(scoped.first { $0.action == "outside" })
    #expect(resumed.thread == seed.thread)
    #expect(outside.thread != seed.thread)
    #expect(Set([seed.id, resumed.id, outside.id]).count == 3)
    for submission in [resumed, outside] {
        let record = try #require(try runtime.store.request(submission.id))
        #expect(record.request.approvalSession?.threadID == submission.thread)
        #expect(record.request.approvalSession?.keyFingerprint == fingerprint)
        #expect(record.request.arguments == ["approve", "two words", "", "--literal"])
    }
    let resumedResult = try fixture.result(resumed.receipt)
    #expect(resumedResult.state == .succeeded)
    if case .execution(let execution) = resumedResult.completion {
        #expect(execution.termination == .exited(status: 0))
        #expect(execution.stdout == "approve [REDACTED]\n")
    } else {
        Issue.record("Expected the approved command to finish executing.")
    }
    #expect(try runtime.store.codexNoticeDelivery(for: resumed.id) == .queued)
    #expect(try fixture.result(outside.receipt).state == .pending)
    await runtime.beginShutdown().value

    let reopened = try StagefrightRuntime(environment: environment, codexQueue: queue)
    for submission in submissions {
        #expect(try reopened.store.codexNoticeDelivery(for: submission.id) == .queued)
        #expect(try reopened.store.claimNextCodexNotice() == nil)
        let result = try helperJSON(helper, ["result", submission.receipt], environment: environment)
        #expect(result["state"] as? String == (submission.action == "approve" ? "succeeded" : "denied"))
        #expect((result["id"] as? String).flatMap(UUID.init(uuidString:)) == submission.id)
    }
    await reopened.beginShutdown().value
}

private struct FixtureSubmission: Decodable {
    let id: UUID
    let thread: UUID
    let action: String
    let receipt: String
}

private func helperJSON(_ path: URL, _ arguments: [String], environment: [String: String]) throws -> [String: Any] {
    let response = try invokeHelper(path, arguments, environment: environment)
    try #require(response.status == 0)
    return try #require(JSONSerialization.jsonObject(with: response.output) as? [String: Any])
}

private func invokeHelper(_ path: URL, _ arguments: [String], environment: [String: String]) throws -> (status: Int32, output: Data) {
    let process = Process()
    process.executableURL = path
    process.arguments = arguments
    process.environment = environment
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    defer { if process.isRunning { process.terminate() } }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, data)
}
#endif
