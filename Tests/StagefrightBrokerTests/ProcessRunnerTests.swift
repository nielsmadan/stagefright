import Darwin
import Foundation
@testable import StagefrightBroker
import StagefrightCore
import Testing

@Test func directLaunchPreservesExactArgumentsAndProvidesEOFOnStdin() async throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    let command = try fixture.executable(body: #"""
        printf 'cwd=%s\n' "$(pwd -P)"
        printf 'arg=<%s>\n' "$@"
        if IFS= read -r line; then
            printf 'stdin=has data\n'
        else
            printf 'stdin=EOF\n'
        fi
        printf 'credential=%s\n' "$STAGEFRIGHT_TEST_TOKEN"
        printf 'locale=%s\n' "$LANG"
        printf 'parent-canary=%s\n' "${STAGEFRIGHT_PARENT_CANARY-unset}"
        """#)
    try fixture.bind(command)
    let arguments = ["leading space and trailing ", "$(printf expanded); > output", "", "🎭\n'line'"]
    let (request, _) = try fixture.submit(arguments: arguments)
    let result = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(request.id)))
    let captured = try execution(from: result)
    #expect(result.state == .succeeded)
    let resolved = try #require(realpath(fixture.directory.path, nil))
    defer { free(resolved) }
    let expected = ["cwd=\(String(cString: resolved))"]
        + arguments.map { "arg=<\($0)>" }
        + ["stdin=EOF", "credential=[REDACTED]", "locale=en_US.UTF-8", "parent-canary=unset", ""]
    #expect(captured.stdout == expected.joined(separator: "\n"))
    #expect(captured.stderr == "")
}

@Test func directLaunchDoesNotInheritOpenFileDescriptors() async throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    let fd = open("/dev/null", O_RDONLY)
    try #require(fd >= 0)
    defer { close(fd) }
    let exposed = fcntl(fd, F_DUPFD, 100)
    try #require(exposed >= 100)
    defer { close(exposed) }
    try fixture.bind(fixture.executable(body: #"""
        if [ -e "/dev/fd/$1" ]; then
            printf 'parent descriptor inherited'
        else
            printf 'parent descriptor closed'
        fi
        """#))
    let (request, _) = try fixture.submit(arguments: [String(exposed)])
    let result = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(request.id)))
    #expect(try execution(from: result).stdout == "parent descriptor closed")
}

@Test func statefulToolGetsAFreshPrivateHomeThatLeavesTheReviewedProjectUntouched() async throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    let project = fixture.directory.appendingPathComponent("empty-project")
    let outside = fixture.directory.appendingPathComponent("outside-home")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
    let marker = outside.appendingPathComponent("preserve")
    try Data("keep".utf8).write(to: marker)
    try #require(chmod(outside.path, 0o555) == 0)
    defer { chmod(outside.path, 0o700) }
    try fixture.bind(fixture.executable(body: #"""
        set -e
        root="$HOME"
        if [ -n "$root" ]; then root="$root/"; fi
        config="$root.config/gh"
        state="$root.local/state/gh"
        mkdir -p "$config" "$state"
        printf 'fixture' > "$config/hosts.yml"
        printf 'device' > "$state/device-id"
        ln -s "$1" "$state/linked"
        mkdir -p "$state/cache/dependency"
        printf 'cached' > "$state/cache/dependency/module"
        chmod 555 "$state/cache/dependency" "$state/cache"
        printf '%s\n' "$HOME"
        stat -f '%Lp:%u' "$HOME"
        """#))

    var homes: Set<String> = []
    for _ in 0 ..< 2 {
        let (request, _) = try fixture.submit(arguments: [outside.path], directory: project.path)
        let result = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(request.id)))
        let captured = try execution(from: result)
        try #require(captured.termination == .exited(status: 0))
        let lines = captured.stdout.split(separator: "\n").map(String.init)
        let home = try #require(lines.first)
        #expect(home.hasPrefix("/"))
        #expect(lines == [home, "700:\(geteuid())"])
        let inserted = homes.insert(home).inserted
        #expect(inserted)
        #expect(FileManager.default.fileExists(atPath: home) == false)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: project.path) == [])
    #expect(try String(contentsOf: marker, encoding: .utf8) == "keep")
    var attributes = stat()
    try #require(lstat(outside.path, &attributes) == 0)
    #expect(attributes.st_mode & 0o777 == 0o555)
}

@Test func bothPipesDrainToCompletionAfterReachingTheRetentionLimit() async throws {
    let fixture = try BrokerFixture(runner: RunnerConfiguration(timeout: .seconds(5)))
    defer { fixture.remove() }
    try fixture.bind(fixture.executable(body: #"""
        printf 'out:'
        printf 'err:' >&2
        (yes o | head -c 262144 && printf 'stdout drained\n' >> drainage.log) &
        (yes e | head -c 262144 && printf 'stderr drained\n' >> drainage.log) >&2 &
        wait
        printf 'completed writes'
        """#))
    let (request, _) = try fixture.submit()
    let result = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(request.id)))
    let captured = try execution(from: result)
    #expect(captured.termination == .exited(status: 0))
    #expect(captured.stdout.hasPrefix("out:o\no\n"))
    #expect(captured.stderr.hasPrefix("err:e\ne\n"))
    #expect(captured.stdout.utf8.count == StagefrightLimits.outputBytes)
    #expect(captured.stderr.utf8.count == StagefrightLimits.outputBytes)
    #expect(captured.stdoutTruncated)
    #expect(captured.stderrTruncated)
    let log = try String(contentsOf: fixture.directory.appendingPathComponent("drainage.log"), encoding: .utf8)
    #expect(Set(log.split(separator: "\n")) == ["stdout drained", "stderr drained"])
}

@Test func deadlineCoversAChildThatStillHoldsPipesAfterItsLeaderExits() async throws {
    let fixture = try BrokerFixture(runner: RunnerConfiguration(timeout: .milliseconds(500)))
    defer { fixture.remove() }
    try fixture.bind(fixture.executable(body: #"""
        (/bin/sleep 20) &
        printf 'leader finished\n'
        printf '%s\n' "$HOME"
        exit 0
        """#))
    let (request, _) = try fixture.submit()
    let started = ContinuousClock.now
    let result = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(request.id)))
    let captured = try execution(from: result)
    #expect(result.state == .failed)
    #expect(captured.termination == .timedOut)
    let lines = captured.stdout.split(separator: "\n")
    #expect(lines.first == "leader finished")
    let home = try #require(lines.last)
    #expect(home.hasPrefix("/"))
    #expect(FileManager.default.fileExists(atPath: String(home)) == false)
    #expect(captured.stdoutTruncated)
    #expect(started.duration(to: .now) < .seconds(15))
}

@Test func signalExitAndSpawnFailureAreDifferentResults() async throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    try fixture.bind(fixture.executable(body: "kill -TERM $$"))
    let (signaled, _) = try fixture.submit()
    let signaledResult = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(signaled.id)))
    #expect(try execution(from: signaledResult).termination == .signaled(signal: SIGTERM))

    let unavailableInterpreter = fixture.directory.appendingPathComponent("unavailable-interpreter").path
    try fixture.bind(fixture.executable(body: "printf 'not started'", interpreter: unavailableInterpreter))
    let (badLaunch, _) = try fixture.submit()
    let notStarted = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(badLaunch.id)))
    #expect(try execution(from: notStarted).termination ==
        .notStarted(message: CredentialBrokerError.launch(ENOENT).localizedDescription))
}

@Test func literalRedactionRemovesMatchesAcrossReadsIncludingMultibyteSplits() {
    let token = "ababac🎭"
    var capture = OutputCapture(token: token)
    for chunk in [Array("mismatch:ababababac".utf8), Array("🎭".utf8.prefix(1)), Array("🎭 after:abab".utf8.dropFirst())] {
        chunk.withUnsafeBufferPointer { capture.append($0) }
    }
    #expect(capture.finish(reachedEOF: true) == "mismatch:abab[REDACTED] after:abab")
}

@Test func replacementDoesNotRecreateTheTokenAtACaptureBoundary() {
    var capture = OutputCapture(token: "A[")
    Array("AA[".utf8).withUnsafeBufferPointer { capture.append($0) }
    #expect(capture.finish(reachedEOF: true) == "A■")
}

@Test(arguments: ["\u{0600}[", "]\u{0301}"])
func replacementChecksDelimiterBytesInsideGraphemeClusters(token: String) {
    let input = "\u{0600}" + token + "\u{0301}"
    var capture = OutputCapture(token: token)
    Array(input.utf8).withUnsafeBufferPointer { capture.append($0) }
    #expect(capture.finish(reachedEOF: true).utf8.elementsEqual("\u{0600}■\u{0301}".utf8))
}

@Test func invalidUTF8RepairCannotRecreateTheTokenInStoredOutput() async throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    let command = try fixture.executable(body: #"""
        printf 'valid:%s invalid:A\377B\n' "$STAGEFRIGHT_TEST_TOKEN"
        printf 'unrelated:\377\n' >&2
        """#)
    try fixture.broker.saveBinding(
        id: fixture.bindingID, executable: command, environmentVariable: fixture.variable, token: "A\u{FFFD}B",
        description: "Output redaction fixture"
    )
    let (request, receipt) = try fixture.submit()
    _ = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(request.id)))
    let stored = try fixture.store.result(receipt: receipt)
    let captured = try execution(from: stored)
    #expect(captured.stdout == "valid:[REDACTED] invalid:[REDACTED]\n")
    #expect(captured.stderr == "unrelated:\u{FFFD}\n")
}

@Test func clippingAMultibyteInputScalarDoesNotIntroduceAnUnredactedReplacementCharacter() {
    let filler = String(repeating: "A", count: StagefrightLimits.outputBytes - 1)
    var capture = OutputCapture(token: "\u{FFFD}")
    Array((filler + "🎭").utf8).withUnsafeBufferPointer { capture.append($0) }
    #expect(capture.finish(reachedEOF: true) == filler + "[")
    #expect(capture.truncated)
}

@Test func aMultibyteMarkerClippedDuringRepairLeavesAValidFinalPrefix() {
    let filler = String(repeating: "A", count: StagefrightLimits.outputBytes - 2)
    var capture = OutputCapture(token: "\u{FFFD}[")
    (Array(filler.utf8) + [0xFF, UInt8(ascii: "[")]).withUnsafeBufferPointer { capture.append($0) }
    #expect(capture.finish(reachedEOF: true) == filler)
    #expect(capture.truncated)
}

@Test func truncationNeverRetainsAnyPartOfAMatchOrAnUnfinishedSecretPrefix() {
    let filler = String(repeating: "A", count: StagefrightLimits.outputBytes - 2)
    let token = "secret-canary"
    var atLimit = OutputCapture(token: token)
    let chunks = [Array((filler + "secret-").utf8), Array("canary".utf8)]
    for chunk in chunks {
        chunk.withUnsafeBufferPointer { atLimit.append($0) }
    }
    #expect(atLimit.finish(reachedEOF: true) == filler + "[R")
    #expect(atLimit.truncated)

    var incomplete = OutputCapture(token: token)
    Array("retained:secret-".utf8).withUnsafeBufferPointer { incomplete.append($0) }
    #expect(incomplete.finish(reachedEOF: false) == "retained:")
    #expect(incomplete.truncated)
}

@Test func childPATHKeepsSystemDirectoriesFirstAndAddsTheBindingDirectoryLast() throws {
    let fixture = try BrokerFixture()
    defer { fixture.remove() }
    let colon = fixture.directory.appendingPathComponent("a:b")
    try FileManager.default.createDirectory(
        at: colon, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
    )
    let runner = RunnerConfiguration()
    func path(_ directory: String) -> [String] {
        (runner.environment(variable: "TOKEN", token: "t", home: "/tmp", bindingDirectory: directory)["PATH"] ?? "")
            .split(separator: ":").map(String.init)
    }

    let own = path(fixture.directory.path)
    #expect(own.first == "/usr/bin")
    #expect(own.last == fixture.directory.path)
    #expect(path("/usr/bin").filter { $0 == "/usr/bin" } == ["/usr/bin"])
    #expect(path(colon.path) == path("/usr/bin"))
}
