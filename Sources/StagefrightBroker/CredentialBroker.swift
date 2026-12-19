import Darwin
import Foundation
import Security
import StagefrightCore
import Synchronization

public enum BindingPreset: String, CaseIterable, Identifiable, Sendable {
    case gh, cf

    public var id: String { rawValue }
    public var environmentVariable: String {
        switch self {
        case .gh: "GH_TOKEN"
        case .cf: "CLOUDFLARE_API_TOKEN"
        }
    }
}

public enum CredentialBrokerError: Error, Equatable, LocalizedError, Sendable {
    case credentialRequired
    case invalidCredential
    case reservedEnvironmentVariable
    case invalidExecutable
    case executableChanged
    case agentChosenExecutableChanged
    case directoryChanged
    case bindingChanged
    case invalidArguments
    case keychain(Int32)
    case credentialCleanupFailed
    case launch(Int32)
    case ruleRevoked
    case claimUnavailable
    case terminalUnavailable
    case terminalAttachmentTimedOut
    case terminalCancelled
    case terminalHelperUnavailable
    case terminalHelperChanged
    case terminalCredentialVariable
    case interactiveBusy

    public var errorDescription: String? {
        switch self {
        case .credentialRequired:
            "A token is required. Add or replace the binding token in Settings."
        case .invalidCredential:
            "Use a nonblank token of at most 8 KiB that contains no NUL."
        case .reservedEnvironmentVariable:
            "Use a credential variable that does not configure the process or its interpreter."
        case .invalidExecutable:
            "Select a readable, executable file using its absolute path."
        case .executableChanged:
            "The executable changed. Review it in Settings and submit a new request."
        case .agentChosenExecutableChanged:
            "The command’s executable changed after it was submitted. Submit a new request."
        case .directoryChanged:
            "The reviewed working directory changed or is no longer accessible."
        case .bindingChanged:
            "The reviewed binding was changed or removed. Submit a new request."
        case .invalidArguments:
            "The command contains a NUL and could not be started."
        case .keychain(let status):
            "Stagefright could not access its Keychain item (\(status))."
        case .credentialCleanupFailed:
            "The binding was changed, but Stagefright could not remove its previous Keychain item."
        case .launch(let code):
            "The command could not be started. \(String(cString: strerror(code)))"
        case .ruleRevoked: "The auto-approval rule was revoked before launch."
        case .claimUnavailable:
            "Stagefright could not record the command outcome for its execution claim."
        case .terminalUnavailable:
            "Stagefright could not open a terminal for this command. Check your default terminal and submit the request again."
        case .terminalAttachmentTimedOut:
            "The terminal did not connect. Check your default terminal and submit the request again."
        case .terminalCancelled:
            "The interactive session closed before the command started."
        case .terminalHelperUnavailable:
            "Stagefright could not verify its bundled terminal helper. Open a trusted Stagefright app bundle."
        case .terminalHelperChanged:
            "The bundled terminal helper changed. Relaunch Stagefright from a trusted app bundle."
        case .terminalCredentialVariable:
            "TERM is reserved for terminal configuration. Choose a different credential variable for interactive commands."
        case .interactiveBusy:
            "Finish the active terminal session before approving another interactive command."
        }
    }
}

public final class CredentialBroker: Sendable {
    private let store: RequestStore
    private let credentials: any CredentialStorage
    private let runner: RunnerConfiguration
    private let terminalLauncher: TerminalLauncher?
    private let terminalHandoffDirectory: URL
    private let bindingsAndLaunch = NSLock()
    private let acceptingExecutions = Mutex(true)
    private let interactiveActive = Atomic(false)
    private let executionQueue = DispatchQueue(label: "Stagefright.Execution", qos: .userInitiated)
    private let interactiveQueue = DispatchQueue(label: "Stagefright.InteractiveExecution", qos: .userInitiated)

    public var interactiveCommandActive: Bool { interactiveActive.load(ordering: .acquiring) }

    public convenience init(store: RequestStore, terminalLauncher: TerminalLauncher? = nil) {
        self.init(store: store, credentials: KeychainCredentials(), terminalLauncher: terminalLauncher)
    }

    #if DEBUG
    public convenience init(store: RequestStore, isolatedKeychainAt url: URL, terminalLauncher: TerminalLauncher? = nil) throws {
        var attributes = stat()
        guard url.isFileURL, lstat(url.path, &attributes) == 0,
              attributes.st_mode & S_IFMT == S_IFREG, attributes.st_uid == geteuid() else {
            throw StagefrightPathError.insecurePath(url.path)
        }
        var keychain: SecKeychain?
        let status = SecKeychainOpen(url.path, &keychain)
        guard status == errSecSuccess, let keychain else {
            throw CredentialBrokerError.keychain(status)
        }
        self.init(store: store, credentials: KeychainCredentials(keychain: keychain), terminalLauncher: terminalLauncher,
                  terminalHandoffDirectory: url.deletingLastPathComponent())
    }
    #endif

    init(store: RequestStore, credentials: any CredentialStorage, runner: RunnerConfiguration = RunnerConfiguration(),
         terminalLauncher: TerminalLauncher? = nil,
         terminalHandoffDirectory: URL = StagefrightPaths.currentUser.directory.deletingLastPathComponent()
             .appendingPathComponent("Stagefright Terminal", isDirectory: true)) {
        self.store = store
        self.credentials = credentials
        if let authority = credentials as? any ApprovalRuleAuthority { store.configureRuleAuthority(authority) }
        self.runner = runner
        self.terminalLauncher = terminalLauncher
        self.terminalHandoffDirectory = terminalHandoffDirectory
    }

    public static func inspectDirectory(_ path: String) throws -> DirectoryInspection {
        do {
            let directory = try CheckedDirectory(path)
            return DirectoryInspection(identity: directory.identity, effectivePath: directory.effectivePath)
        } catch {
            throw RequestStoreError.invalidRequest("Select an existing, accessible working directory.")
        }
    }

    public static func inspectExecutable(_ path: String) throws -> PinnedExecutable {
        guard path.hasPrefix("/"), let resolved = realpath(path, nil) else { throw RequestStoreError.commandNotExecutable }
        defer { free(resolved) }
        do {
            return try CheckedExecutable(String(cString: resolved)).pinned
        } catch {
            throw RequestStoreError.commandNotExecutable
        }
    }

    @discardableResult
    public func saveBinding(
        id: String,
        executable: String,
        environmentVariable: String,
        token: String? = nil,
        description: String? = nil,
        attachedExecutables: [String] = [],
        editing original: ConfiguredBinding? = nil
    ) throws -> BindingVersion {
        if let description { try BindingSummary.validateDescription(description) }
        if let original, original.id == id, let description, description != original.description, token == nil,
           Self.sameSettings(original.version.definition, executable: executable, attached: attachedExecutables,
                             variable: environmentVariable) {
            try store.setDescription(description, for: original.version)
            return original.version
        }
        let checked = try CheckedExecutable(executable)
        let attached = try attachedExecutables.map(CheckedExecutable.init)
        try Self.validateEnvironmentVariable(environmentVariable)
        return try bindingsAndLaunch.withLock {
            let current = try store.binding(id)
            if let original, original.version != current {
                throw RequestStoreError.invalidBinding("The binding changed. Reopen it before saving.")
            }
            try checked.verifyPath()
            try attached.forEach { try $0.verifyPath() }
            let pins = attached.map(\.pinned)
            if token == nil, let current,
               Self.sameSettings(current.definition, executable: executable, attached: attachedExecutables,
                                 variable: environmentVariable),
               current.definition.executableSHA256 == checked.sha256,
               current.definition.attachedExecutables == pins {
                if let description { try store.setDescription(description, for: current) }
                return current
            }

            let secret = try token ?? current.flatMap { try credentials.token(account: $0.definition.credential.keychainAccount) }
            guard let secret else { throw CredentialBrokerError.credentialRequired }
            try Self.validateToken(secret)
            if current == nil, description == nil {
                throw RequestStoreError.invalidBinding("Enter a description visible to agents.")
            }

            let account = UUID().uuidString
            try credentials.add(secret, account: account)
            let saved: BindingVersion
            do {
                saved = try store.saveBinding(BindingDefinition(
                    id: id,
                    executable: executable,
                    executableSHA256: checked.sha256,
                    credential: CredentialBinding(keychainAccount: account, environmentVariable: environmentVariable),
                    attachedExecutables: pins
                ), description: description)
            } catch {
                try? credentials.remove(account: account)
                throw error
            }
            if let current { try removeToken(for: current) }
            return saved
        }
    }

    private static func sameSettings(
        _ definition: BindingDefinition, executable: String, attached: [String], variable: String
    ) -> Bool {
        definition.executable.utf8.elementsEqual(executable.utf8)
            && definition.attachedExecutables.count == attached.count
            && zip(definition.attachedExecutables, attached).allSatisfy { $0.path.utf8.elementsEqual($1.utf8) }
            && definition.credential.environmentVariable.utf8.elementsEqual(variable.utf8)
    }

    @discardableResult
    public func removeBinding(_ id: String) throws -> Bool {
        try bindingsAndLaunch.withLock {
            guard let current = try store.binding(id), try store.removeBinding(id) else { return false }
            try removeToken(for: current)
            return true
        }
    }

    public func approveAndExecute(_ reviewed: RequestSnapshot) async throws -> RequestResult? {
        let approved = try acceptingExecutions.withLock { accepting in
            guard accepting else { return false }
            if reviewed.interactive {
                guard !interactiveCommandActive else { throw CredentialBrokerError.interactiveBusy }
                interactiveActive.store(true, ordering: .releasing)
            }
            var committed = false
            defer {
                if reviewed.interactive, !committed { interactiveActive.store(false, ordering: .releasing) }
            }
            committed = try store.approve(reviewed)
            return committed
        }
        guard approved else { return nil }
        defer {
            if reviewed.interactive { interactiveActive.store(false, ordering: .releasing) }
        }
        return try await onExecutionQueue(interactive: reviewed.interactive) { [self] in try executeApproved(reviewed) }
    }

    public func grantAndExecute(_ reviewed: RequestSnapshot) async throws -> RequestResult? {
        let rule = try acceptingExecutions.withLock { accepting -> ApprovalRule? in
            guard accepting else { return nil }
            return try store.grantAndApprove(reviewed)
        }
        guard let rule else { return nil }
        return try await onExecutionQueue { [self] in try executeApproved(reviewed, rule: rule) }
    }

    public func scheduleApproved(_ reviewed: RequestSnapshot, rule: ApprovalRule) {
        executionQueue.async { [self] in
            do { _ = try executeApproved(reviewed, rule: rule) }
            catch { NSLog("Stagefright could not process approval for request %@", reviewed.id.uuidString) }
        }
    }

    private func executeApproved(_ reviewed: RequestSnapshot, rule: ApprovalRule? = nil) throws -> RequestResult? {
        let claim = try acceptingExecutions.withLock { try $0 ? store.claim(reviewed, ruleID: rule?.id) : nil }
        if let claim { return try execute(claim, rule: rule) }
        return try store.request(reviewed.id)?.result
    }

    public func revokeRule(_ rule: ApprovalRule) throws {
        try bindingsAndLaunch.withLock { try store.revokeRule(rule) }
    }

    public func stopAcceptingExecutions() {
        acceptingExecutions.withLock { $0 = false }
        store.stopAutoApprovals()
    }

    public func waitForActiveExecution() async {
        await drain(executionQueue)
        await drain(interactiveQueue)
    }

    private func drain(_ queue: DispatchQueue) async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }

    private func execute(_ claim: ExecutionClaim, rule: ApprovalRule?) throws -> RequestResult {
        let result: ExecutionResult?
        do {
            result = try run(claim, rule: rule)
        } catch {
            let message = (error as? CredentialBrokerError)?.localizedDescription
                ?? (error as? RequestStoreError)?.errorDescription
                ?? "Stagefright could not validate the approved command."
            result = ExecutionResult(termination: .notStarted(message: message))
        }
        return try finish(claim, with: result)
    }

    private func run(_ claim: ExecutionClaim, rule: ApprovalRule?) throws -> ExecutionResult? {
        let terminal: InteractiveTerminal?
        if claim.request.interactive {
            guard let terminalLauncher else { throw CredentialBrokerError.terminalHelperUnavailable }
            try requireActive(claim.request.binding)
            guard claim.request.binding.definition.credential.environmentVariable != "TERM" else {
                throw CredentialBrokerError.terminalCredentialVariable
            }
            terminal = try InteractiveTerminal(launcher: terminalLauncher, directory: terminalHandoffDirectory,
                                               timeout: runner.attachmentTimeout) {
                guard acceptingExecutions.withLock({ $0 }) else { throw CredentialBrokerError.terminalCancelled }
            }
        } else {
            terminal = nil
        }
        let home = try PrivateCommandHome()
        defer { home.remove() }
        let (child, token) = try bindingsAndLaunch.withLock {
            if let rule, try !store.permitsLaunch(rule, claim: claim) {
                throw CredentialBrokerError.ruleRevoked
            }
            return try start(claim.request, home: home.path, rule: rule, terminal: terminal)
        }
        return child?.capture(token: token, timeout: claim.request.interactive ? runner.interactiveTimeout : runner.timeout) {
            !acceptingExecutions.withLock { $0 }
        }
    }

    private func start(_ request: RequestSnapshot, home: String, rule: ApprovalRule?,
                       terminal: InteractiveTerminal?) throws -> (SpawnedCommand?, String) {
        try requireActive(request.binding)
        let definition = request.binding.definition
        let directory = try CheckedDirectory(request.directory)
        guard directory.identity == request.workingDirectoryIdentity,
              directory.effectivePath.utf8.elementsEqual((request.effectiveDirectory ?? request.directory).utf8) else {
            throw CredentialBrokerError.directoryChanged
        }
        let executable = try Self.verified(
            request.executable,
            or: request.origin.isAgentChosen ? .agentChosenExecutableChanged : .executableChanged
        )
        if request.origin != .primary {
            _ = try Self.verified(definition.primaryExecutable, or: .executableChanged)
        }
        let variable = definition.credential.environmentVariable
        try Self.validateEnvironmentVariable(variable)
        guard let token = try credentials.token(account: definition.credential.keychainAccount) else {
            throw CredentialBrokerError.credentialRequired
        }
        try Self.validateToken(token)
        do {
            let child = try SpawnedCommand.launch(
                executable: executable,
                argumentZero: request.startedAs ?? executable.path,
                arguments: request.arguments,
                directory: directory,
                environment: runner.environment(
                    variable: variable, token: token, home: home, bindingDirectory: definition.primaryExecutable.directory,
                    terminalType: terminal?.terminalType
                ), terminal: terminal,
                validateExpiry: { if let rule { try store.checkGrantExpiry(rule) } },
                shouldStop: { !acceptingExecutions.withLock { $0 } }
            ) {
                try requireActive(request.binding)
                if let terminal {
                    guard acceptingExecutions.withLock({ $0 }), terminal.connection.pollRelayEvent() == .idle else {
                        throw CredentialBrokerError.terminalCancelled
                    }
                }
            }
            return (child, token)
        } catch CredentialBrokerError.executableChanged where request.origin.isAgentChosen {
            throw CredentialBrokerError.agentChosenExecutableChanged
        }
    }

    private static func verified(_ pin: PinnedExecutable, or failure: CredentialBrokerError) throws -> CheckedExecutable {
        guard let executable = try? CheckedExecutable(pin.path), executable.sha256 == pin.sha256 else { throw failure }
        return executable
    }

    private func finish(_ claim: ExecutionClaim, with result: ExecutionResult?) throws -> RequestResult {
        let finished: Bool = if let result {
            try store.finish(claim, with: result)
        } else {
            try store.finishUnknown(claim)
        }
        guard finished, let record = try store.request(claim.request.id) else {
            throw CredentialBrokerError.claimUnavailable
        }
        return record.result
    }

    private func requireActive(_ binding: BindingVersion) throws {
        guard try store.binding(binding.id) == binding else { throw CredentialBrokerError.bindingChanged }
    }

    private func removeToken(for binding: BindingVersion) throws {
        do {
            try credentials.remove(account: binding.definition.credential.keychainAccount)
        } catch {
            throw CredentialBrokerError.credentialCleanupFailed
        }
    }

    private func onExecutionQueue<T: Sendable>(interactive: Bool = false,
                                               _ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let queue = interactive ? interactiveQueue : executionQueue
            queue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    private static func validateToken(_ value: String) throws {
        guard value.utf8.count <= 8 * 1024, !value.utf8.contains(0),
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CredentialBrokerError.invalidCredential
        }
    }

    private static func validateEnvironmentVariable(_ variable: String) throws {
        let reserved = [
            "PATH", "LANG", "HOME", "PWD", "SHELL", "TMPDIR", "USER", "LOGNAME",
            "ENV", "BASH_ENV", "ZDOTDIR", "NODE_OPTIONS", "NODE_PATH", "PYTHONPATH", "PYTHONHOME",
        ]
        let prefixes = ["LC_", "DYLD_", "LD_"]
        guard !reserved.contains(variable), !prefixes.contains(where: { variable.hasPrefix($0) }) else {
            throw CredentialBrokerError.reservedEnvironmentVariable
        }
    }
}
