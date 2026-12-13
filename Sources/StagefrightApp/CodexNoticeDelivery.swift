import Darwin
import Foundation
import OSLog
import StagefrightCore

struct CodexNoticeDeliveryWorker: Sendable {
    let store: RequestStore
    let send: @Sendable (CodexNotice) async -> CodexNoticeAttempt

    func run(signals: AsyncStream<Void>) async {
        let logger = Logger(subsystem: "com.nielsmadan.stagefright", category: "codex-notices")
        for await _ in signals {
            do {
                while !Task.isCancelled, let notice = try store.claimNextCodexNotice() {
                    let result = await send(notice)
                    try store.finishCodexNotice(notice, attempt: result)
                    if result == .failed {
                        logger.notice("A Codex notice could not be queued. The request result remains available.")
                    }
                }
            } catch {
                logger.error("Could not process the Stagefright Codex notice queue.")
            }
        }
    }

    static func shouldWake(on change: RequestStoreChange) -> Bool {
        switch change {
        case .stateChanged, .recoveredExecutions: true
        case .submitted, .scoresChanged, .bindingsChanged, .rulesChanged: false
        }
    }
}

struct CodexQueue: Sendable {
    private static let defaultPath = ["/usr/bin", "/bin", "/usr/sbin", "/sbin", "/opt/homebrew/bin", "/usr/local/bin"]
    let searchDirectories: [String]
    let timeout: Duration
    private let trustedEnvironment: CodexRoutingEnvironment?
    private let temporaryDirectory: String?

    init(environment: [String: String], accountHome: String, timeout: Duration = .seconds(5)) {
        let local = URL(fileURLWithPath: accountHome, isDirectory: true).appendingPathComponent(".local/bin").path
        let selected = environment["PATH"]?.split(separator: ":").map(String.init) ?? []
        searchDirectories = [local] + selected.filter(CodexRoutingEnvironment.isAbsolutePath) + Self.defaultPath
        trustedEnvironment = CodexRoutingEnvironment.configured(environment: environment, accountHome: accountHome)
        temporaryDirectory = environment["TMPDIR"].flatMap { CodexRoutingEnvironment.isAbsolutePath($0) ? $0 : nil }
        self.timeout = timeout
    }

    func send(_ notice: CodexNotice) async -> CodexNoticeAttempt {
        await Task.detached(priority: .utility) { attempt(notice) }.value
    }

    private func attempt(_ notice: CodexNotice) -> CodexNoticeAttempt {
        guard let route = trustedEnvironment, route == notice.environment else { return .failed }
        guard let executable = searchDirectories.lazy.map({ $0 + "/codex" }).first(where: {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: $0, isDirectory: &isDirectory)
                && !isDirectory.boolValue && FileManager.default.isExecutableFile(atPath: $0)
        }) else { return .failed }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: route.codexHome, isDirectory: &isDirectory),
              isDirectory.boolValue else { return .failed }
        let argv = [
            executable, "queue", "--thread", notice.threadID.uuidString.lowercased(),
            "--message", "Stagefright request \(notice.requestID.uuidString.lowercased()) finished with state \(notice.state.rawValue).",
            "--resume",
        ]
        let path = searchDirectories.joined(separator: ":")
        var envp = ["HOME=\(route.home)", "CODEX_HOME=\(route.codexHome)", "PATH=\(path)", "LANG=en_US.UTF-8"]
        if let temporaryDirectory { envp.append("TMPDIR=\(temporaryDirectory)") }
        guard let pid = Self.spawn(argv: argv, environment: envp, directory: route.home) else { return .failed }

        let deadline = ContinuousClock.now.advanced(by: timeout)
        while true {
            var status: Int32 = 0
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { return status == 0 ? .queued : .failed }
            if result < 0, errno != EINTR { return .failed }
            if ContinuousClock.now >= deadline {
                kill(-pid, SIGKILL)
                DispatchQueue.global(qos: .utility).async {
                    var status: Int32 = 0
                    while waitpid(pid, &status, 0) < 0, errno == EINTR {}
                }
                return .failed
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    private static func spawn(argv: [String], environment: [String], directory: String) -> pid_t? {
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0 else { return nil }
        let changeDirectory: Int32
        if #available(macOS 26, *) {
            changeDirectory = posix_spawn_file_actions_addchdir(&actions, directory)
        } else {
            changeDirectory = posix_spawn_file_actions_addchdir_np(&actions, directory)
        }
        guard changeDirectory == 0 else { return nil }

        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        var signals = sigset_t()
        sigemptyset(&signals)
        guard posix_spawnattr_setsigmask(&attributes, &signals) == 0,
              posix_spawnattr_setflags(
                &attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGMASK)
              ) == 0 else { return nil }

        var arguments = argv.map { strdup($0) } + [nil]
        var variables = environment.map { strdup($0) } + [nil]
        defer {
            arguments.forEach { free($0) }
            variables.forEach { free($0) }
        }
        guard arguments.dropLast().allSatisfy({ $0 != nil }), variables.dropLast().allSatisfy({ $0 != nil }) else {
            return nil
        }
        var pid: pid_t = 0
        return posix_spawn(&pid, argv[0], &actions, &attributes, &arguments, &variables) == 0 ? pid : nil
    }
}
