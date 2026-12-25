import Darwin
import Foundation
@testable import StagefrightApp
import StagefrightCore
import Testing

#if DEBUG
@Test(.timeLimit(.minutes(1)))
func codexDeliveryUsesOnlyTheAppsTrustedProfileAndDoesNotExtractReviewText() async throws {
    let fixture = try RuntimeFixture()
    defer { fixture.remove() }
    let physical = try physicalFixtureDirectory(fixture.paths.directory)
    let home = physical.appendingPathComponent("account")
    let profile = home.appendingPathComponent(".codex")
    let fakeProfile = fixture.paths.directory.appendingPathComponent("untrusted")
    let codex = home.appendingPathComponent(".local/bin/codex")
    let invocation = home.appendingPathComponent("invocation")
    try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: fakeProfile, withIntermediateDirectories: false)
    try FileManager.default.createDirectory(at: codex.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("""
        #!/bin/sh
        printf '%s\n' "$HOME" "$CODEX_HOME" "$PWD" "$FIXTURE_TOKEN" "$@" >> "$HOME/invocation"

        """.utf8).write(to: codex)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: codex.path)
    let environment = [
        "STAGEFRIGHT_STATE_DIR": fixture.paths.directory.path,
        "STAGEFRIGHT_QA": "1",
        "PATH": "/usr/bin:/bin",
        "HOME": home.path,
        "CODEX_HOME": profile.path,
        "FIXTURE_TOKEN": "synthetic-notice-must-not-inherit",
    ]
    let queue = CodexQueue(environment: environment, accountHome: home.path)
    let runtime = try StagefrightRuntime(environment: environment, codexQueue: queue)
    try fixture.bind(using: runtime)
    let route = try #require(CodexRoutingEnvironment.configured(environment: environment, accountHome: home.path))
    let trusted = try submitNotice(fixture, route: route, thread: UUID())
    let untrusted = try submitNotice(
        fixture, route: CodexRoutingEnvironment(home: route.home, codexHome: fakeProfile.path), thread: UUID()
    )
    #expect(try runtime.store.deny(trusted.id, reason: "Synthetic private reviewer text"))
    #expect(try runtime.store.deny(untrusted.id, reason: "Different synthetic private reviewer text"))
    let stoppedAt = ContinuousClock.now.advanced(by: .seconds(3))
    while try runtime.store.codexNoticeDelivery(for: untrusted.id) != .failed, ContinuousClock.now < stoppedAt {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(try runtime.store.codexNoticeDelivery(for: trusted.id) == .queued)
    #expect(try runtime.store.codexNoticeDelivery(for: untrusted.id) == .failed)
    #expect(try fixture.result(untrusted.receipt).completion == .denied(reason: "Different synthetic private reviewer text"))
    let lines = try String(contentsOf: invocation, encoding: .utf8).components(separatedBy: "\n")
    #expect(lines == [
        route.home, route.codexHome, home.path, "", "queue", "--thread",
        trusted.thread.uuidString.lowercased(), "--message",
        "Stagefright request \(trusted.id.uuidString.lowercased()) finished with state denied.", "--resume", "",
    ])
    await runtime.beginShutdown().value
}

@Test(.timeLimit(.minutes(1)))
func normalShutdownPreservesInFlightNoticeOutcomeAndLeavesUnclaimedNoticeForRestart() async throws {
    let fixture = try RuntimeFixture()
    defer { fixture.remove() }
    let home = try physicalFixtureDirectory(fixture.paths.directory)
    let codex = home.appendingPathComponent(".local/bin/codex")
    let started = home.appendingPathComponent("started-queue")
    let allowExit = home.appendingPathComponent("allow-queue-exit")
    defer { try? Data().write(to: allowExit) }
    try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: false)
    try FileManager.default.createDirectory(at: codex.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("""
        #!/bin/sh
        printf '%s\\n' "$3" >> "$HOME/started-queue"
        while [ ! -e "$HOME/allow-queue-exit" ]; do /bin/sleep 0.02; done

        """.utf8).write(to: codex)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: codex.path)
    let environment = [
        "STAGEFRIGHT_STATE_DIR": home.path, "STAGEFRIGHT_QA": "1", "PATH": "/usr/bin:/bin", "HOME": home.path,
    ]
    let queue = CodexQueue(environment: environment, accountHome: home.path, timeout: .seconds(10))
    let runtime = try StagefrightRuntime(environment: environment, codexQueue: queue)
    try fixture.bind(using: runtime)
    let route = try #require(CodexRoutingEnvironment.configured(environment: environment, accountHome: home.path))
    let first = try submitNotice(fixture, route: route, thread: UUID())
    let second = try submitNotice(fixture, route: route, thread: UUID())
    #expect(try runtime.store.deny(first.id))
    let startDeadline = ContinuousClock.now.advanced(by: .seconds(4))
    while !FileManager.default.fileExists(atPath: started.path), ContinuousClock.now < startDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(FileManager.default.fileExists(atPath: started.path))
    #expect(try runtime.store.codexNoticeDelivery(for: first.id) == .claimed)
    #expect(try runtime.store.deny(second.id))
    let shutdown = runtime.beginShutdown()
    let handoffDeadline = ContinuousClock.now.advanced(by: .milliseconds(500))
    while FileManager.default.fileExists(atPath: fixture.paths.socket.path), ContinuousClock.now < handoffDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(throws: SocketTransportError.endpointInUse) {
        _ = try StagefrightRuntime(environment: environment, codexQueue: queue)
    }
    #expect(try runtime.store.codexNoticeDelivery(for: first.id) == .claimed)
    try Data().write(to: allowExit)
    await shutdown.value
    #expect(try runtime.store.codexNoticeDelivery(for: first.id) == .queued)
    #expect(try runtime.store.codexNoticeDelivery(for: second.id) == .pending)
    let reopened = try StagefrightRuntime(environment: environment, codexQueue: queue)
    let deliveryDeadline = ContinuousClock.now.advanced(by: .seconds(4))
    while try reopened.store.codexNoticeDelivery(for: second.id) != .queued, ContinuousClock.now < deliveryDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(try reopened.store.codexNoticeDelivery(for: first.id) == .queued)
    #expect(try reopened.store.codexNoticeDelivery(for: second.id) == .queued)
    #expect(try String(contentsOf: started, encoding: .utf8).split(separator: "\n").map(String.init)
        == [first.thread.uuidString.lowercased(), second.thread.uuidString.lowercased()])
    await reopened.beginShutdown().value
}

@Test(.timeLimit(.minutes(1)))
func codexDeliveryDeadlineStopsTheQueueProcessAndRetainsTheResult() async throws {
    let fixture = try RuntimeFixture()
    defer { fixture.remove() }
    let home = try physicalFixtureDirectory(fixture.paths.directory)
    let profile = home.appendingPathComponent(".codex")
    let codex = home.appendingPathComponent(".local/bin/codex")
    try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false)
    try FileManager.default.createDirectory(at: codex.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("""
        #!/bin/sh
        printf '%s\n' "$$" > "$HOME/started-queue"
        /bin/sleep 30

        """.utf8).write(to: codex)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: codex.path)
    let environment = [
        "STAGEFRIGHT_STATE_DIR": home.path, "STAGEFRIGHT_QA": "1", "PATH": "/usr/bin:/bin", "HOME": home.path,
    ]
    let queue = CodexQueue(environment: environment, accountHome: home.path, timeout: .seconds(1))
    let runtime = try StagefrightRuntime(environment: environment, codexQueue: queue)
    try fixture.bind(using: runtime)
    let route = try #require(CodexRoutingEnvironment.configured(environment: environment, accountHome: home.path))
    let submission = try submitNotice(fixture, route: route, thread: UUID())
    #expect(try runtime.store.deny(submission.id, reason: "Terminal without delivery"))
    let deadline = ContinuousClock.now.advanced(by: .seconds(4))
    while try runtime.store.codexNoticeDelivery(for: submission.id) != .failed, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(try runtime.store.codexNoticeDelivery(for: submission.id) == .failed)
    let pidText = try String(contentsOf: home.appendingPathComponent("started-queue"), encoding: .utf8)
    let pid = try #require(pid_t(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
    let exitDeadline = ContinuousClock.now.advanced(by: .seconds(4))
    while kill(pid, 0) == 0, ContinuousClock.now < exitDeadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(kill(pid, 0) == -1)
    await runtime.beginShutdown().value
    let reopened = try StagefrightRuntime(environment: environment, codexQueue: queue)
    #expect(try reopened.store.codexNoticeDelivery(for: submission.id) == .failed)
    #expect(try reopened.store.claimNextCodexNotice() == nil)
    #expect(try fixture.result(submission.receipt).completion == .denied(reason: "Terminal without delivery"))
    await reopened.beginShutdown().value
}

func physicalFixtureDirectory(_ directory: URL) throws -> URL {
    let path = try #require(realpath(directory.path, nil))
    defer { free(path) }
    return URL(fileURLWithPath: String(cString: path), isDirectory: true)
}

private func submitNotice(
    _ fixture: RuntimeFixture, route: CodexRoutingEnvironment, thread: UUID
) throws -> (id: UUID, receipt: String, thread: UUID) {
    let receipt = try RequestReceipt.generate()
    let request = SubmitRequest(
        binding: "fixture", arguments: ["the command's output"], directory: fixture.paths.directory.path,
        reason: "Review this request", receipt: receipt, codexThreadID: thread,
        codexEnvironment: route
    )
    guard case .success(let result) = try fixture.client.request(.submit(request)) else {
        throw IPCFailure(code: .internalError, message: "Synthetic notice submission failed.")
    }
    return (result.id, receipt, thread)
}
#endif
