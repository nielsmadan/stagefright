import Darwin
import Foundation
import StagefrightCore

struct RunnerConfiguration: Sendable {
    private static let localAdministratorGroup: gid_t = 80
    let timeout: Duration
    let interactiveTimeout: Duration
    let attachmentTimeout: Duration
    let fixtureEnvironment: [String: String]

    init(timeout: Duration = .seconds(60), interactiveTimeout: Duration = .seconds(900),
         attachmentTimeout: Duration = .seconds(60), fixtureEnvironment: [String: String] = [:]) {
        self.timeout = timeout
        self.interactiveTimeout = interactiveTimeout
        self.attachmentTimeout = attachmentTimeout
        self.fixtureEnvironment = fixtureEnvironment
    }

    func environment(variable: String, token: String, home: String, bindingDirectory: String,
                     terminalType: String? = nil) -> [String: String] {
        let standard = ["/usr/bin", "/bin", "/usr/sbin", "/sbin", "/opt/homebrew/bin", "/usr/local/bin"]
        let extra = standard.contains(bindingDirectory) || bindingDirectory.contains(":") ? [] : [bindingDirectory]
        let directories = standard + extra
        var values = [
            "PATH": directories.filter(Self.passesDirectoryModeCheck).joined(separator: ":"),
            "LANG": "en_US.UTF-8",
            "HOME": home,
        ]
        if let terminalType { values["TERM"] = terminalType }
        values.merge(fixtureEnvironment, uniquingKeysWith: { baseline, _ in baseline })
        values[variable] = token
        return values
    }

    private static func passesDirectoryModeCheck(_ path: String) -> Bool {
        var attributes = stat()
        return stat(path, &attributes) == 0
            && attributes.st_mode & S_IFMT == S_IFDIR
            && (attributes.st_uid == 0 || attributes.st_uid == geteuid())
            && attributes.st_mode & 0o002 == 0
            && (attributes.st_mode & 0o020 == 0 || attributes.st_gid == localAdministratorGroup)
    }
}

struct SpawnedCommand {
    private enum Streams {
        case pipes(OwnedDescriptor, OwnedDescriptor)
        case terminal(TerminalConnection, OwnedDescriptor)
    }

    private let pid: pid_t
    private let streams: Streams

    static func launch(
        executable: CheckedExecutable,
        argumentZero: String,
        arguments: [String],
        directory: CheckedDirectory,
        environment: [String: String],
        terminal: InteractiveTerminal? = nil,
        validateExpiry: () throws -> Void = {},
        shouldStop: () -> Bool = { false },
        validateBinding: () throws -> Void
    ) throws -> Self? {
        let commandArguments = [argumentZero] + arguments
        if let terminal {
            let status = try CapturePipe()
            let reportFD = fcntl(status.writer.fd, F_DUPFD_CLOEXEC, 4)
            guard reportFD >= 0 else { throw CredentialBrokerError.launch(errno) }
            let report = OwnedDescriptor(reportFD)
            defer {
                status.writer.close()
                report.close()
                terminal.device.close()
            }
            let pid = try spawn(
                executable: executable, arguments: commandArguments, directory: directory,
                environment: environment, terminal: terminal, validateExpiry: validateExpiry, validateBinding: validateBinding
            ) { actions in
                for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
                    try checkLaunch(posix_spawn_file_actions_adddup2(&actions, terminal.device.fd, descriptor))
                }
                try checkLaunch(posix_spawn_file_actions_adddup2(&actions, report.fd, 3))
            }
            status.writer.close()
            report.close()
            terminal.device.close()
            switch launchReport(status.reader, shouldStop: { shouldStop() || terminal.connection.peerDisconnected }) {
            case .rejected(let error):
                reapInBackground(pid)
                if error == ESTALE { throw CredentialBrokerError.executableChanged }
                throw CredentialBrokerError.launch(error)
            case .unknown:
                killTerminal(pid: pid, controller: terminal.controller)
                reapInBackground(pid)
                return nil
            case .started:
                return Self(pid: pid, streams: .terminal(terminal.connection, terminal.controller))
            }
        }
        let output = try CapturePipe()
        let error = try CapturePipe()
        defer {
            output.writer.close()
            error.writer.close()
        }
        let pid = try spawn(
            executable: executable, arguments: commandArguments, directory: directory,
            environment: environment, terminal: nil, validateExpiry: validateExpiry, validateBinding: validateBinding
        ) { actions in
            try checkLaunch(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
            try checkLaunch(posix_spawn_file_actions_adddup2(&actions, output.writer.fd, STDOUT_FILENO))
            try checkLaunch(posix_spawn_file_actions_adddup2(&actions, error.writer.fd, STDERR_FILENO))
        }
        return Self(pid: pid, streams: .pipes(output.reader, error.reader))
    }

    private static func spawn(
        executable: CheckedExecutable,
        arguments: [String],
        directory: CheckedDirectory,
        environment: [String: String],
        terminal: InteractiveTerminal?,
        validateExpiry: () throws -> Void,
        validateBinding: () throws -> Void,
        configureIO: (inout posix_spawn_file_actions_t?) throws -> Void
    ) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        try checkLaunch(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try setDirectory(&actions, directory.descriptor.fd)
        try configureIO(&actions)

        var attributes: posix_spawnattr_t?
        try checkLaunch(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        var signals = sigset_t()
        sigemptyset(&signals)
        try checkLaunch(posix_spawnattr_setsigmask(&attributes, &signals))
        sigaddset(&signals, SIGPIPE)
        try checkLaunch(posix_spawnattr_setsigdefault(&attributes, &signals))
        try checkLaunch(posix_spawnattr_setflags(
            &attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
        ))

        var pid: pid_t = 0
        let launchPath = terminal?.helper.path ?? executable.path
        let helperArguments = terminal.map { [
            $0.helper.path,
            "--internal-terminal-exec",
            executable.path,
            executable.launchFingerprint,
        ] } ?? []
        try withCStringArray(helperArguments + arguments) { argv in
            try withCStringArray(environment.map { "\($0.key)=\($0.value)" }) { envp in
                try validateBinding()
                try directory.verifyPath()
                try executable.verifyPath()
                if let terminal {
                    do { try terminal.helper.verifyPath() }
                    catch { throw CredentialBrokerError.terminalHelperChanged }
                }
                try validateExpiry()
                let result = withExtendedLifetime((directory, executable, terminal)) {
                    posix_spawn(&pid, launchPath, &actions, &attributes, argv, envp)
                }
                try checkLaunch(result)
            }
        }
        return pid
    }

    func capture(token: String, timeout: Duration, shouldStop: () -> Bool = { false }) -> ExecutionResult? {
        switch streams {
        case .terminal(let connection, let controller):
            waitForTerminal(connection, controller: controller, timeout: timeout, shouldStop: shouldStop)
        case .pipes(let stdout, let stderr):
            capturePipes([stdout, stderr], token: token, timeout: timeout)
        }
    }

    private func capturePipes(_ readers: [OwnedDescriptor], token: String, timeout: Duration) -> ExecutionResult? {
        var output = readers.map { _ in OutputCapture(token: token) }
        var reachedEOF = readers.map { _ in false }
        var pollSet = readers.map { pollfd(fd: $0.fd, events: Int16(POLLIN), revents: 0) }
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        let deadline = ContinuousClock.now.advanced(by: timeout)
        defer { readers.forEach { $0.close() } }

        while true {
            // Keep the leader waitable while descendants can hold pipes, so its process-group ID cannot be reused.
            if pollSet.allSatisfy({ $0.fd < 0 }) {
                var status: Int32 = 0
                let result = waitpid(pid, &status, WNOHANG)
                if result == pid {
                    return Self.result(termination(status), output: output, reachedEOF: reachedEOF)
                }
                if result < 0, errno != EINTR { return nil }
            }

            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else {
                kill(-pid, SIGKILL)
                reapInBackground(pid)
                return Self.result(.timedOut, output: output, reachedEOF: reachedEOF)
            }
            let parts = min(remaining, .milliseconds(50)).components
            let wait = Int32(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
            let ready = poll(&pollSet, nfds_t(pollSet.count), max(1, wait))
            if ready < 0, errno == EINTR { continue }
            if ready < 0 {
                for index in readers.indices {
                    readers[index].close()
                    pollSet[index].fd = -1
                }
                continue
            }
            for index in readers.indices where pollSet[index].revents != 0 && pollSet[index].fd >= 0 {
                let count = buffer.withUnsafeMutableBytes { read(pollSet[index].fd, $0.baseAddress, $0.count) }
                if count > 0 {
                    buffer.withUnsafeBufferPointer {
                        output[index].append(UnsafeBufferPointer(rebasing: $0[..<count]))
                    }
                } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                    reachedEOF[index] = count == 0
                    readers[index].close()
                    pollSet[index].fd = -1
                }
            }
        }
    }

    private enum LaunchReport {
        case started, rejected(Int32), unknown
    }

    private static func launchReport(_ descriptor: OwnedDescriptor, shouldStop: () -> Bool) -> LaunchReport {
        defer { descriptor.close() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        var event = pollfd(fd: descriptor.fd, events: Int16(POLLIN), revents: 0)
        var status: Int32 = 0
        var initialized = false
        while ContinuousClock.now < deadline, !shouldStop() {
            let ready = poll(&event, 1, 50)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { return .unknown }
            let count = read(descriptor.fd, &status, MemoryLayout<Int32>.size)
            if count == 0 { return initialized ? .started : .unknown }
            if count == MemoryLayout<Int32>.size {
                if status == 0, !initialized {
                    initialized = true
                    continue
                }
                return status > 0 ? .rejected(status) : .unknown
            }
            if count < 0, errno == EINTR || errno == EAGAIN { continue }
            return .unknown
        }
        return .unknown
    }

    private func waitForTerminal(_ connection: TerminalConnection, controller: OwnedDescriptor, timeout: Duration,
                                 shouldStop: () -> Bool) -> ExecutionResult? {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var relayFinished = false
        while true {
            if !relayFinished {
                switch connection.pollRelayEvent(waitMilliseconds: 50) {
                case .idle: break
                case .finished: relayFinished = true
                case .ready, .disconnected: return stopTerminal(controller)
                }
            } else {
                _ = poll(nil, 0, 50)
            }
            if relayFinished {
                var status: Int32 = 0
                let result = waitpid(pid, &status, WNOHANG)
                if result == pid { return ExecutionResult(termination: termination(status)) }
                if result < 0, errno != EINTR { return nil }
            }
            if shouldStop() { return stopTerminal(controller) }
            if ContinuousClock.now >= deadline {
                Self.killTerminal(pid: pid, controller: controller)
                reapInBackground(pid)
                return ExecutionResult(termination: .timedOut)
            }
        }
    }

    private static func killTerminal(pid: pid_t, controller: OwnedDescriptor) {
        let foreground = tcgetpgrp(controller.fd)
        if foreground > 0, foreground != pid, tcgetsid(controller.fd) == pid {
            kill(-foreground, SIGKILL)
        }
        kill(-pid, SIGKILL)
        controller.close()
    }

    private func stopTerminal(_ controller: OwnedDescriptor) -> ExecutionResult? {
        Self.killTerminal(pid: pid, controller: controller)
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while ContinuousClock.now < deadline {
            var status: Int32 = 0
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { return ExecutionResult(termination: termination(status)) }
            if result < 0, errno != EINTR { return nil }
            _ = poll(nil, 0, 50)
        }
        reapInBackground(pid)
        return nil
    }

    private static func result(
        _ termination: ExecutionTermination,
        output: [OutputCapture],
        reachedEOF: [Bool]
    ) -> ExecutionResult {
        var stdout = output[0]
        var stderr = output[1]
        let stdoutText = stdout.finish(reachedEOF: reachedEOF[0])
        let stderrText = stderr.finish(reachedEOF: reachedEOF[1])
        return ExecutionResult(
            termination: termination, stdout: stdoutText, stderr: stderrText,
            stdoutTruncated: stdout.truncated, stderrTruncated: stderr.truncated
        )
    }
}

private func termination(_ status: Int32) -> ExecutionTermination {
    let signal = status & 0x7F
    return signal == 0 ? .exited(status: (status >> 8) & 0xFF) : .signaled(signal: signal)
}

private struct CapturePipe {
    let reader: OwnedDescriptor
    let writer: OwnedDescriptor

    init() throws {
        var pair: [Int32] = [-1, -1]
        guard pipe(&pair) == 0 else { throw CredentialBrokerError.launch(errno) }
        let reader = OwnedDescriptor(pair[0])
        let writer = OwnedDescriptor(pair[1])
        try reader.configureForSpawn()
        try writer.configureForSpawn()
        guard fcntl(reader.fd, F_SETFL, O_NONBLOCK) == 0 else { throw CredentialBrokerError.launch(errno) }
        self.reader = reader
        self.writer = writer
    }
}

private func setDirectory(_ actions: inout posix_spawn_file_actions_t?, _ descriptor: Int32) throws {
    if #available(macOS 26, *) {
        try checkLaunch(posix_spawn_file_actions_addfchdir(&actions, descriptor))
    } else {
        try checkLaunch(posix_spawn_file_actions_addfchdir_np(&actions, descriptor))
    }
}

private func checkLaunch(_ status: Int32) throws {
    guard status == 0 else { throw CredentialBrokerError.launch(status) }
}

private func withCStringArray<T>(
    _ strings: [String],
    _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws -> T
) throws -> T {
    guard strings.allSatisfy({ !$0.utf8.contains(0) }) else { throw CredentialBrokerError.invalidArguments }
    var pointers = strings.map { strdup($0) }
    defer { pointers.forEach { free($0) } }
    guard pointers.allSatisfy({ $0 != nil }) else { throw CredentialBrokerError.launch(ENOMEM) }
    pointers.append(nil)
    return try pointers.withUnsafeMutableBufferPointer { try body($0.baseAddress!) }
}

private func reapInBackground(_ pid: pid_t) {
    DispatchQueue.global(qos: .utility).async {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1, errno == EINTR {}
    }
}
