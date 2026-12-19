import CStagefrightTerminal
import Darwin
import Foundation
@testable import StagefrightBroker
@testable import StagefrightCore
import Synchronization
import Testing

@Test(.timeLimit(.minutes(1)))
func interactiveCommandUsesControllingTerminalAndKeepsTranscriptLocal() async throws {
    let probe = try TerminalProbe(replies: [("Value: ", "synthetic input\n"), ("Confirm: ", "y\n")])
    let fixture = try BrokerFixture(
        runner: RunnerConfiguration(interactiveTimeout: .seconds(8), attachmentTimeout: .seconds(5)),
        terminalLauncher: probe.launcher()
    )
    defer { fixture.remove() }
    try Data().write(to: fixture.directory.appendingPathComponent("reviewed-directory"))
    let command = try fixture.executable(body: #"""
        [ -t 0 ] && [ -t 1 ] && [ -t 2 ] || exit 10
        [ "$TERM" = xterm-256color ] || exit 11
        [ "$(/bin/stty size </dev/tty)" = '31 95' ] || exit 12
        [ "$1" = 'spaces and $literal' ] && [ -f reviewed-directory ] || exit 13
        /bin/stty -echo </dev/tty || exit 14
        printf 'Value: ' >/dev/tty
        IFS= read -r value </dev/tty || exit 15
        /bin/stty echo </dev/tty
        printf '\nConfirm: ' >&2
        IFS= read -r confirm </dev/tty || exit 16
        [ "$value" = 'synthetic input' ] && [ "$confirm" = y ] || exit 17
        printf '\nreceived input using <%s>\n' "$STAGEFRIGHT_TEST_TOKEN"
        exit 7
        """#)
    try fixture.bind(command)
    let (request, receipt) = try fixture.submit(arguments: ["spaces and $literal"], interactive: true)
    let reviewed = try fixture.reviewed(request.id)
    let result = try #require(try await fixture.broker.approveAndExecute(reviewed))
    #expect(result.state == .failed)
    let captured = try execution(from: result)
    #expect(captured == ExecutionResult(termination: .exited(status: 7), outputCaptured: false))
    #expect(try fixture.store.result(receipt: receipt).completion == .execution(captured))
    let output = try await probe.output()
    #expect(output.contains("received input using <\(fixture.canary)>"))
    #expect(!output.contains("synthetic input"))
}

@Test(.timeLimit(.minutes(1)))
func closingInteractiveTerminalStopsTheRunningCommand() async throws {
    let probe = try TerminalProbe(replies: [], disconnectAt: "Running: ")
    let fixture = try BrokerFixture(
        runner: RunnerConfiguration(interactiveTimeout: .seconds(8), attachmentTimeout: .seconds(5)),
        terminalLauncher: probe.launcher()
    )
    defer { fixture.remove() }
    try fixture.bind(fixture.executable(body: "trap '' HUP TERM\nprintf 'Running: '\n/bin/sleep 30"))
    let (request, _) = try fixture.submit(interactive: true)
    let result = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(request.id)))
    #expect(try execution(from: result).termination == .signaled(signal: SIGKILL))
    #expect(try await probe.output().contains("Running: "))
}

@Test(.timeLimit(.minutes(1)))
func closingInteractiveTerminalStopsItsForegroundJob() async throws {
    let probe = try TerminalProbe(replies: [], disconnectAt: "Foreground: ")
    let fixture = try BrokerFixture(terminalLauncher: probe.launcher())
    defer { fixture.remove() }
    _ = try fixture.executable(name: "foreground", body: #"""
        trap '' HUP TERM
        set -- $(/bin/ps -o pgid= -p $$)
        group=$1
        [ "$group" != "$$" ] || exit 20
        attempts=0
        while kill -0 "$group" 2>/dev/null; do
            attempts=$((attempts + 1))
            [ "$attempts" -lt 100 ] || exit 21
            /bin/sleep 0.02
        done
        /bin/sleep 30 &
        worker=$!
        printf '%s\n' "$$" "$PPID" "$group" "$worker" > job
        printf 'Foreground: '
        wait "$worker"
        """#)
    try fixture.bind("/bin/bash")
    let (request, _) = try fixture.submit(
        arguments: ["--noprofile", "--norc", "-i", "-c", "/usr/bin/true | ./foreground; printf 'finished'"],
        interactive: true
    )
    let result = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(request.id)))
    #expect(try execution(from: result).termination == .signaled(signal: SIGKILL))
    let job = try String(contentsOf: fixture.directory.appendingPathComponent("job"), encoding: .utf8)
    let ids = job.split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
    try #require(ids.count == 4)
    let child = ids[0], leader = ids[1], group = ids[2], worker = ids[3]
    defer {
        if getsid(child) == leader || getsid(worker) == leader { kill(-group, SIGKILL) }
    }
    #expect(child != group)
    #expect(group != leader)
    _ = try await waitFor {
        let childGone = kill(child, 0) == -1 && errno == ESRCH
        let workerGone = kill(worker, 0) == -1 && errno == ESRCH
        return childGone && workerGone ? true : nil
    }
    #expect(try await probe.output().contains("Foreground: "))
}

@Test func interactiveRequestWithNoTerminalAttachmentNeverStarts() async throws {
    let helper = try builtTerminalHelper()
    let launcher = try TerminalLauncher(helperURL: helper) { _, completion in completion(true) }
    let fixture = try BrokerFixture(
        runner: RunnerConfiguration(attachmentTimeout: .milliseconds(100)), terminalLauncher: launcher
    )
    defer { fixture.remove() }
    try fixture.bind(fixture.executable(body: "touch started"))
    let (request, _) = try fixture.submit(interactive: true)
    let result = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(request.id)))
    #expect(try execution(from: result)
        .termination == .notStarted(message: CredentialBrokerError.terminalAttachmentTimedOut.localizedDescription))
    #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("started").path))
}

@Test(.timeLimit(.minutes(1)))
func interactiveCommandWaitsForAuthenticatedRelayReadiness() async throws {
    let helper = try builtTerminalHelper()
    let attached = Mutex(false)
    let rejectedTicket = Mutex(false)
    let finished = Mutex(false)
    let launcher = try TerminalLauncher(helperURL: helper) { script, completion in
        DispatchQueue.global(qos: .userInitiated).async {
            defer { finished.withLock { $0 = true } }
            do {
                let directory = script.deletingLastPathComponent()
                let socket = directory.appendingPathComponent("s")
                let ticket = try SessionKeyFile.read(path: directory.appendingPathComponent("attachment.key").path)
                let deadline = try SocketDeadline(timeout: 5)
                func connect(_ ticket: String) throws -> Int32 {
                    let descriptor = try connectVerifiedSocket(socket, deadline: deadline)
                    do {
                        let greeting = TerminalGreeting(
                            ticket: ticket,
                            rows: 24,
                            columns: 80,
                            pixelWidth: 0,
                            pixelHeight: 0,
                            term: "xterm-256color"
                        )
                        try writeFrame(JSONEncoder().encode(greeting), to: descriptor, deadline: deadline)
                        return descriptor
                    } catch {
                        close(descriptor)
                        throw error
                    }
                }
                let incorrect = try connect(RequestReceipt.generate())
                defer { close(incorrect) }
                try deadline.wait(for: POLLIN, on: incorrect)
                var byte: UInt8 = 0
                rejectedTicket.withLock { $0 = recv(incorrect, &byte, 1, 0) == 0 }
                let descriptor = try connect(ticket)
                defer { close(descriptor) }
                try deadline.wait(for: POLLIN, on: descriptor)
                var controller: Int32 = -1
                guard sf_receive_terminal_descriptor(descriptor, &controller) == 0
                else { throw TerminalProbeError("PTY descriptor missing.") }
                defer { close(controller) }
                attached.withLock { $0 = true }
                completion(true)
                try deadline.wait(for: POLLIN, on: descriptor)
            } catch { completion(false) }
        }
    }
    let fixture = try BrokerFixture(runner: RunnerConfiguration(attachmentTimeout: .seconds(2)), terminalLauncher: launcher)
    defer { fixture.remove() }
    try fixture.bind(fixture.executable(body: "touch started"))
    let (request, _) = try fixture.submit(interactive: true)
    let result = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(request.id)))
    _ = try await waitFor { finished.withLock { $0 } ? true : nil }
    #expect(rejectedTicket.withLock { $0 })
    #expect(attached.withLock { $0 })
    #expect(try execution(from: result)
        .termination == .notStarted(message: CredentialBrokerError.terminalAttachmentTimedOut.localizedDescription))
    #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("started").path))
}

@Test(.timeLimit(.minutes(1)))
func interactiveSessionLeavesOrdinaryExecutionAvailableAndStopsOnShutdown() async throws {
    let probe = try TerminalProbe(replies: [], allowRelayFailure: true)
    let fixture = try BrokerFixture(runner: RunnerConfiguration(interactiveTimeout: .seconds(8)), terminalLauncher: probe.launcher())
    defer { fixture.remove() }
    let broker = fixture.broker
    try fixture.bind(fixture.executable(body: #"""
        if [ "$1" = prompt ]; then
            printf 'Waiting: '
            touch waiting
            trap '' HUP TERM
            /bin/sleep 30
        else
            printf 'ordinary result'
        fi
        """#))
    let (interactive, receipt) = try fixture.submit(arguments: ["prompt"], interactive: true)
    let reviewed = try fixture.reviewed(interactive.id)
    async let activeDecision = broker.approveAndExecute(reviewed)
    _ = try await waitFor { FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("waiting").path) ? true : nil }
    #expect(broker.interactiveCommandActive)
    let (other, _) = try fixture.submit(arguments: ["prompt"], interactive: true)
    let otherReview = try fixture.reviewed(other.id)
    await #expect(throws: CredentialBrokerError.interactiveBusy) { try await broker.approveAndExecute(otherReview) }
    #expect(try fixture.store.request(other.id)?.state == .pending)
    let (ordinary, _) = try fixture.submit(arguments: ["ordinary"])
    let ordinaryResult = try #require(try await broker.approveAndExecute(fixture.reviewed(ordinary.id)))
    #expect(try execution(from: ordinaryResult).stdout == "ordinary result")
    #expect(try fixture.store.result(receipt: receipt).state == .running)
    broker.stopAcceptingExecutions()
    let stopped = try #require(try await activeDecision)
    #expect(try execution(from: stopped).termination == .signaled(signal: SIGKILL))
    #expect(try fixture.store.result(receipt: receipt) == stopped)
    #expect(!broker.interactiveCommandActive)
    #expect(try await probe.output().contains("Waiting: "))
}

@Test(.timeLimit(.minutes(1)))
func activeInteractiveDeadlineStopsTheCommand() async throws {
    let probe = try TerminalProbe(replies: [], allowRelayFailure: true)
    let fixture = try BrokerFixture(runner: RunnerConfiguration(interactiveTimeout: .seconds(2)), terminalLauncher: probe.launcher())
    defer { fixture.remove() }
    try fixture.bind(fixture.executable(body: "printf 'Waiting: '\ntrap '' HUP TERM\n/bin/sleep 30"))
    let (request, receipt) = try fixture.submit(interactive: true)
    let result = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(request.id)))
    #expect(try execution(from: result) == ExecutionResult(termination: .timedOut, outputCaptured: false))
    #expect(try fixture.store.result(receipt: receipt) == result)
    #expect(try await probe.output().contains("Waiting: "))
}

@Test(.timeLimit(.minutes(1)))
func interactiveAgentChosenLinkPreservesItsInvocationName() async throws {
    let probe = try TerminalProbe(replies: [])
    let fixture = try BrokerFixture(terminalLauncher: probe.launcher())
    defer { fixture.remove() }
    try fixture.bind(fixture.executable(body: "exit 3"))
    let shim = fixture.directory.appendingPathComponent("terraform")
    try FileManager.default.createSymbolicLink(atPath: shim.path, withDestinationPath: "/bin/zsh")
    let (request, _) = try fixture.submit(command: shim.path, arguments: ["-fc", "print -r -- $ZSH_ARGZERO"], interactive: true)
    let result = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(request.id)))
    #expect(result.state == .succeeded)
    #expect(try await probe.output().split(whereSeparator: \.isNewline).last == "terraform")
}

@Test(.timeLimit(.minutes(1)))
func bindingRotationDuringTerminalAttachmentRequiresFreshReview() async throws {
    let helper = try builtTerminalHelper()
    let pendingScript = Mutex<URL?>(nil)
    let launcher = try TerminalLauncher(helperURL: helper) { script, completion in
        pendingScript.withLock { $0 = script }
        completion(true)
    }
    let fixture = try BrokerFixture(terminalLauncher: launcher)
    defer { fixture.remove() }
    try fixture.bind(fixture.executable(body: "touch started"))
    let (request, receipt) = try fixture.submit(interactive: true)
    let broker = fixture.broker
    let reviewed = try fixture.reviewed(request.id)
    async let decision = broker.approveAndExecute(reviewed)
    let script = try await waitFor { pendingScript.withLock { $0 } }
    try fixture.bind(fixture.executable(name: "replacement", body: "exit 0"))
    let outer = try ProbeTerminal.launch(helper: helper, script: script)
    let relay = Task.detached { try outer.run(replies: [], disconnectAt: nil, allowRelayFailure: true) }
    let result = try #require(try await decision)
    _ = try await relay.value
    #expect(try execution(from: result).termination == .notStarted(message: CredentialBrokerError.bindingChanged.localizedDescription))
    #expect(try fixture.store.result(receipt: receipt) == result)
    #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("started").path))
    #expect(!FileManager.default.fileExists(atPath: script.deletingLastPathComponent().path))
}

@Test func replacingBundledHelperAfterLauncherSetupPreventsInteractiveLaunch() async throws {
    let directory = URL(fileURLWithPath: "/tmp/sf-helper-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let helper = directory.appendingPathComponent("helper")
    try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/echo"), to: helper)
    let opened = Mutex(false)
    let launcher = try TerminalLauncher(helperURL: helper) { _, completion in
        opened.withLock { $0 = true }
        completion(false)
    }
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
    let fixture = try BrokerFixture(directory: directory, terminalLauncher: launcher)
    try fixture.bind(fixture.executable(body: "touch started"))
    let (request, _) = try fixture.submit(interactive: true)
    let result = try #require(try await fixture.broker.approveAndExecute(fixture.reviewed(request.id)))
    #expect(try execution(from: result)
        .termination == .notStarted(message: CredentialBrokerError.terminalHelperChanged.localizedDescription))
    #expect(!opened.withLock { $0 })
}

@Test func selectsAvailableTerminalTypesAndFallsBackForUnknownTypes() {
    #expect(InteractiveTerminal.selectTerminalType("xterm-kitty", available: { $0 == "xterm-kitty" }) == "xterm-kitty")
    #expect(InteractiveTerminal.selectTerminalType("xterm-kitty", available: { _ in false }) == "xterm-256color")
    #expect(InteractiveTerminal.selectTerminalType("../untrusted", available: { _ in true }) == "xterm-256color")
}

private func waitFor<Value>(_ value: () -> Value?) async throws -> Value {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while ContinuousClock.now < deadline {
        if let found = value() { return found }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw TerminalProbeError("The interactive fixture did not become ready.")
}

private final class TerminalTestBundle: NSObject {}

private func builtTerminalHelper() throws -> URL {
    let bundle = Bundle(for: TerminalTestBundle.self).bundleURL
    let products = bundle.deletingLastPathComponent()
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let candidates = [products.appendingPathComponent("stagefright"), root.appendingPathComponent(".build/debug/stagefright")]
    return try #require(candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) })
}

private struct TerminalProbeError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) { self.errorDescription = message }
}

private final class TerminalProbe: Sendable {
    private let helper: URL
    private let replies: [(String, String)]
    private let disconnectAt: String?
    private let allowRelayFailure: Bool
    private let observation = Mutex<Result<String, TerminalProbeError>?>(nil)

    init(replies: [(String, String)], disconnectAt: String? = nil, allowRelayFailure: Bool = false) throws {
        self.helper = try builtTerminalHelper()
        self.replies = replies
        self.disconnectAt = disconnectAt
        self.allowRelayFailure = allowRelayFailure
    }

    func launcher() throws -> TerminalLauncher {
        try TerminalLauncher(helperURL: helper) { [self] script, completion in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let terminal: ProbeTerminal
                do { terminal = try ProbeTerminal.launch(helper: helper, script: script) }
                catch {
                    observation.withLock { $0 = .failure(TerminalProbeError(error.localizedDescription)) }
                    completion(false)
                    return
                }
                completion(true)
                do {
                    let output = try terminal.run(replies: replies, disconnectAt: disconnectAt, allowRelayFailure: allowRelayFailure)
                    observation.withLock { $0 = .success(output) }
                } catch {
                    observation.withLock { $0 = .failure(TerminalProbeError(error.localizedDescription)) }
                }
            }
        }
    }

    func output() async throws -> String {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if let result = observation.withLock({ $0 }) { return try result.get() }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TerminalProbeError("The terminal fixture did not finish.")
    }
}

private struct ProbeTerminal {
    let controller: Int32
    let pid: pid_t

    static func launch(helper: URL, script: URL) throws -> Self {
        var controller: Int32 = -1
        var device: Int32 = -1
        var size = winsize(ws_row: 31, ws_col: 95, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&controller, &device, nil, nil, &size) == 0 else { throw TerminalProbeError("openpty failed") }
        let controllerOwner = OwnedDescriptor(controller)
        let deviceOwner = OwnedDescriptor(device)
        try controllerOwner.configureForSpawn()
        try deviceOwner.configureForSpawn()
        defer { deviceOwner.close() }
        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            try check(posix_spawn_file_actions_adddup2(&actions, deviceOwner.fd, descriptor))
        }
        try check(posix_spawn_file_actions_addopen(&actions, 3, "/dev/null", O_WRONLY, 0))
        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        var pid: pid_t = 0
        let shell = try CheckedExecutable("/bin/sh")
        try strings([helper.path, "--internal-terminal-exec", shell.path, shell.launchFingerprint, "sh", script.path]) { argv in
            try strings(["PATH=/usr/bin:/bin", "TERM=xterm-256color", "LANG=en_US.UTF-8"]) { envp in
                try check(posix_spawn(&pid, helper.path, &actions, &attributes, argv, envp))
            }
        }
        let retained = fcntl(controllerOwner.fd, F_DUPFD_CLOEXEC, 4)
        guard retained >= 0 else {
            kill(-pid, SIGKILL)
            _ = waitpid(pid, nil, 0)
            throw TerminalProbeError("Duplicate test terminal failed")
        }
        return Self(controller: retained, pid: pid)
    }

    func run(replies: [(String, String)], disconnectAt: String?, allowRelayFailure: Bool = false) throws -> String {
        var descriptor = controller
        var reaped = false
        defer {
            if descriptor >= 0 { close(descriptor) }
            if !reaped {
                kill(-pid, SIGKILL)
                _ = waitpid(pid, nil, 0)
            }
        }
        var remaining = ArraySlice(replies)
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            var pending = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pending, 1, 50)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { throw TerminalProbeError("poll failed") }
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count == 0 || (count < 0 && errno == EIO) { break }
            guard count > 0 else { throw TerminalProbeError("read failed") }
            output.append(contentsOf: buffer[..<count])
            let transcript = String(decoding: output, as: UTF8.self)
            if let disconnectAt, transcript.contains(disconnectAt) {
                close(descriptor)
                descriptor = -1
                break
            }
            if let (prompt, reply) = remaining.first, transcript.contains(prompt) {
                let written = Data(reply.utf8).withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
                guard written == reply.utf8.count else { throw TerminalProbeError("write failed") }
                remaining = remaining.dropFirst()
            }
        }
        guard remaining.isEmpty else { throw TerminalProbeError("A requested prompt never arrived.") }
        while ContinuousClock.now < deadline {
            var status: Int32 = 0
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid {
                reaped = true
                if disconnectAt == nil, status != 0,
                   !allowRelayFailure { throw TerminalProbeError("The terminal helper failed: \(status)") }
                return String(decoding: output, as: UTF8.self)
            }
            if waited < 0, errno != EINTR { throw TerminalProbeError("waitpid failed") }
            _ = poll(nil, 0, 20)
        }
        throw TerminalProbeError("The terminal helper did not exit.")
    }

    private static func check(_ status: Int32) throws {
        guard status == 0 else { throw TerminalProbeError("Terminal fixture launch failed: \(status)") }
    }

    private static func strings<T>(_ values: [String],
                                   _ operation: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws -> T) throws -> T {
        var pointers = values.map { strdup($0) }
        defer { pointers.forEach { free($0) } }
        guard pointers.allSatisfy({ $0 != nil }) else { throw TerminalProbeError("Memory allocation failed") }
        pointers.append(nil)
        return try pointers.withUnsafeMutableBufferPointer { try operation($0.baseAddress!) }
    }
}
