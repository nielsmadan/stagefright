import CryptoKit
import Foundation
import Security

public enum StagefrightLimits {
    public static let requestFrameBytes = 128 * 1024
    public static let responseFrameBytes = 512 * 1024
    public static let argumentCount = 256
    public static let argumentBytes = 64 * 1024
    public static let directoryBytes = 4 * 1024
    public static let reasonBytes = 4 * 1024
    public static let outputBytes = 16 * 1024
}

public enum RequestReceipt {
    public static func generate() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = bytes.withUnsafeMutableBytes { random in
            SecRandomCopyBytes(kSecRandomDefault, random.count, random.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw RequestStoreError.randomnessUnavailable(status)
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func isValid(_ receipt: String) -> Bool {
        receipt.utf8.count == 64 && receipt.utf8.allSatisfy {
            (48 ... 57).contains($0) || (97 ... 102).contains($0)
        }
    }

    static func digest(_ receipt: String) -> Data {
        Data(SHA256.hash(data: Data(receipt.utf8)))
    }
}

public struct CredentialBinding: Codable, Equatable, Sendable {
    public let keychainAccount: String
    public let environmentVariable: String

    public init(keychainAccount: String, environmentVariable: String) {
        self.keychainAccount = keychainAccount
        self.environmentVariable = environmentVariable
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.keychainAccount.utf8.elementsEqual(rhs.keychainAccount.utf8)
            && lhs.environmentVariable.utf8.elementsEqual(rhs.environmentVariable.utf8)
    }
}

public struct PinnedExecutable: Codable, Equatable, Sendable {
    public let path: String
    public let sha256: String

    public init(path: String, sha256: String) {
        self.path = path
        self.sha256 = sha256
    }

    public var name: String { URL(fileURLWithPath: path).lastPathComponent }
    public var directory: String { URL(fileURLWithPath: path).deletingLastPathComponent().path }

    public func startName(for command: String?) -> String? {
        guard let command, command.hasPrefix("/") else { return nil }
        let given = URL(fileURLWithPath: command).lastPathComponent
        return given.utf8.elementsEqual(name.utf8) ? nil : given
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.path.utf8.elementsEqual(rhs.path.utf8) && lhs.sha256 == rhs.sha256
    }
}

public enum CommandOrigin: String, Codable, Equatable, Sendable {
    case primary, attached, agentChosen

    public var isAgentChosen: Bool { self == .agentChosen }
}

public struct CommandInspection: Sendable {
    public let command: String
    public let executable: PinnedExecutable

    public init(command: String, executable: PinnedExecutable) {
        self.command = command
        self.executable = executable
    }
}

public struct BindingDefinition: Codable, Equatable, Sendable {
    public static let attachedExecutableLimit = 16

    public let id: String
    public let executable: String
    public let executableSHA256: String
    public let credential: CredentialBinding
    public let attachedExecutables: [PinnedExecutable]

    public init(
        id: String, executable: String, executableSHA256: String, credential: CredentialBinding,
        attachedExecutables: [PinnedExecutable] = []
    ) {
        self.id = id
        self.executable = executable
        self.executableSHA256 = executableSHA256
        self.credential = credential
        self.attachedExecutables = attachedExecutables
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try fields.decode(String.self, forKey: .id)
        self.executable = try fields.decode(String.self, forKey: .executable)
        self.executableSHA256 = try fields.decode(String.self, forKey: .executableSHA256)
        self.credential = try fields.decode(CredentialBinding.self, forKey: .credential)
        self.attachedExecutables = try fields.decodeIfPresent([PinnedExecutable].self, forKey: .attachedExecutables) ?? []
    }

    public var primaryExecutable: PinnedExecutable {
        PinnedExecutable(path: executable, sha256: executableSHA256)
    }

    public func pinnedExecutable(covering command: String, resolvedPath: String?) -> PinnedExecutable? {
        let candidates = [primaryExecutable] + attachedExecutables
        let named: (String) -> PinnedExecutable? = { target in
            target.hasPrefix("/")
                ? candidates.first { $0.path.utf8.elementsEqual(target.utf8) }
                : candidates.first { $0.name.utf8.elementsEqual(target.utf8) }
        }
        return named(command) ?? resolvedPath.flatMap(named)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id.utf8.elementsEqual(rhs.id.utf8)
            && lhs.executable.utf8.elementsEqual(rhs.executable.utf8)
            && lhs.executableSHA256 == rhs.executableSHA256 && lhs.credential == rhs.credential
            && lhs.attachedExecutables == rhs.attachedExecutables
    }
}

public struct BindingVersion: Codable, Equatable, Identifiable, Sendable {
    public let definition: BindingDefinition
    public let revision: Int
    public var id: String { definition.id }
}

public struct ConfiguredBinding: Identifiable, Sendable {
    public let version: BindingVersion
    public let description: String
    public var id: String { version.id }
}

public struct BindingSummary: Codable, Equatable, Sendable {
    public let binding: String
    public let command: String
    public let attachedCommands: [String]
    public let description: String

    public init(binding: String, command: String, attachedCommands: [String] = [], description: String) {
        self.binding = binding
        self.command = command
        self.attachedCommands = attachedCommands
        self.description = description
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.binding = try fields.decode(String.self, forKey: .binding)
        self.command = try fields.decode(String.self, forKey: .command)
        self.attachedCommands = try fields.decodeIfPresent([String].self, forKey: .attachedCommands) ?? []
        self.description = try fields.decode(String.self, forKey: .description)
    }
}

public struct BindingPage: Codable, Equatable, Sendable {
    public let bindings: [BindingSummary]
    public let nextCursor: String?
}

public struct SubmitRequest: Codable, Equatable, Sendable {
    public let binding: String?
    public let command: String?
    public let arguments: [String]
    public let directory: String
    public let reason: String
    public let receipt: String
    public let codexThreadID: UUID?
    public let codexEnvironment: CodexRoutingEnvironment?

    public let grantMode: GrantMode?
    public let grantHandle: String?
    public let sessionKey: String?
    public let interactive: Bool?

    enum CodingKeys: String, CodingKey {
        case grantMode, grantHandle, sessionKey, binding, command, arguments, directory, reason, receipt, codexEnvironment, interactive
        case codexThreadID = "codexThreadId"
    }

    public init(
        binding: String?,
        command: String? = nil,
        arguments: [String],
        directory: String,
        reason: String,
        receipt: String,
        codexThreadID: UUID? = nil,
        codexEnvironment: CodexRoutingEnvironment? = nil,
        sessionKey: String? = nil, grantMode: GrantMode? = nil, grantHandle: String? = nil, interactive: Bool? = nil
    ) {
        self.binding = binding
        self.command = command
        self.arguments = arguments
        self.directory = directory
        self.reason = reason
        self.receipt = receipt
        self.codexThreadID = codexThreadID
        self.codexEnvironment = codexEnvironment
        self.grantMode = grantMode
        self.grantHandle = grantHandle
        self.sessionKey = sessionKey
        self.interactive = interactive == true ? true : nil
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            binding: try fields.decodeIfPresent(String.self, forKey: .binding),
            command: try fields.decodeIfPresent(String.self, forKey: .command),
            arguments: try fields.decode([String].self, forKey: .arguments),
            directory: try fields.decode(String.self, forKey: .directory),
            reason: try fields.decode(String.self, forKey: .reason),
            receipt: try fields.decode(String.self, forKey: .receipt),
            codexThreadID: try fields.decodeIfPresent(UUID.self, forKey: .codexThreadID),
            codexEnvironment: try fields.decodeIfPresent(CodexRoutingEnvironment.self, forKey: .codexEnvironment),
            sessionKey: try fields.decodeIfPresent(String.self, forKey: .sessionKey),
            grantMode: try fields.decodeIfPresent(GrantMode.self, forKey: .grantMode),
            grantHandle: try fields.decodeIfPresent(String.self, forKey: .grantHandle),
            interactive: try fields.decodeIfPresent(Bool.self, forKey: .interactive)
        )
    }
}

public struct CodexRoutingEnvironment: Codable, Sendable {
    public let home: String
    public let codexHome: String

    public init(home: String, codexHome: String) {
        self.home = home
        self.codexHome = codexHome
    }

    public static func configured(environment: [String: String], accountHome: String) -> Self? {
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? accountHome
        let codexHome = environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".codex").path
        guard Self.isAbsolutePath(home), Self.isAbsolutePath(codexHome) else { return nil }
        return Self(
            home: URL(fileURLWithPath: home).standardizedFileURL.path,
            codexHome: URL(fileURLWithPath: codexHome).standardizedFileURL.path
        )
    }

    public static func isAbsolutePath(_ value: String) -> Bool {
        value.hasPrefix("/") && value.utf8.count <= StagefrightLimits.directoryBytes && !value.utf8.contains(0)
    }
}

extension CodexRoutingEnvironment: Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.home.utf8.elementsEqual(rhs.home.utf8)
            && lhs.codexHome.utf8.elementsEqual(rhs.codexHome.utf8)
    }
}

public struct CodexNotice: Equatable, Sendable {
    public let requestID: UUID
    public let threadID: UUID
    public let state: RequestState
    public let environment: CodexRoutingEnvironment
}

public enum CodexNoticeDelivery: String, Equatable, Sendable {
    case pending, claimed, queued, failed, interrupted
}

public enum CodexNoticeAttempt: String, Equatable, Sendable {
    case queued, failed
}

public struct WorkingDirectoryIdentity: Codable, Equatable, Sendable {
    public let device: UInt64
    public let inode: UInt64

    public init(device: UInt64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }
}

public struct DirectoryInspection: Sendable {
    public let identity: WorkingDirectoryIdentity
    public let effectivePath: String

    public init(identity: WorkingDirectoryIdentity, effectivePath: String) {
        self.identity = identity
        self.effectivePath = effectivePath
    }
}

public struct RequestSnapshot: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let binding: BindingVersion
    public let executable: PinnedExecutable
    public let origin: CommandOrigin
    public let startedAs: String?
    public let arguments: [String]
    public let directory: String
    public let effectiveDirectory: String?
    public let reason: String
    public let codexThreadID: UUID?
    public let workingDirectoryIdentity: WorkingDirectoryIdentity
    public let submittedAt: Date

    public internal(set) var grantMode: GrantMode?
    package var grantHandleDigest: Data?
    public internal(set) var approvalSession: ApprovalSession?
    public internal(set) var interactive = false

    public var distinctSubmittedDirectory: String? {
        effectiveDirectory?.utf8.elementsEqual(directory.utf8) == true ? nil : directory
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.binding == rhs.binding
            && lhs.executable == rhs.executable && lhs.origin == rhs.origin
            && lhs.startedAs.map { Data($0.utf8) } == rhs.startedAs.map { Data($0.utf8) }
            && lhs.arguments.count == rhs.arguments.count
            && zip(lhs.arguments, rhs.arguments).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
            && lhs.directory.utf8.elementsEqual(rhs.directory.utf8)
            && lhs.effectiveDirectory.map { Data($0.utf8) } == rhs.effectiveDirectory.map { Data($0.utf8) }
            && lhs.reason.utf8.elementsEqual(rhs.reason.utf8)
            && lhs.interactive == rhs.interactive
            && lhs.grantMode == rhs.grantMode && lhs.grantHandleDigest == rhs.grantHandleDigest
            && lhs.codexThreadID == rhs.codexThreadID && lhs.approvalSession == rhs.approvalSession
            && lhs.workingDirectoryIdentity == rhs.workingDirectoryIdentity && lhs.submittedAt == rhs.submittedAt
    }
}

public enum RequestState: String, Codable, Equatable, Sendable {
    case pending, approved, running, succeeded, failed, denied, outcomeUnknown

    public var isTerminal: Bool {
        switch self {
        case .succeeded, .failed, .denied, .outcomeUnknown: true
        case .pending, .approved, .running: false
        }
    }
}

public enum ExecutionTermination: Codable, Equatable, Sendable {
    case exited(status: Int32)
    case signaled(signal: Int32)
    case timedOut
    case notStarted(message: String)
}

public struct ExecutionResult: Codable, Equatable, Sendable {
    public let termination: ExecutionTermination
    public let stdout: String
    public let stderr: String
    public let stdoutTruncated: Bool
    public let stderrTruncated: Bool
    public let outputCaptured: Bool?

    public init(
        termination: ExecutionTermination,
        stdout: String = "",
        stderr: String = "",
        stdoutTruncated: Bool = false,
        stderrTruncated: Bool = false,
        outputCaptured: Bool? = nil
    ) {
        if case .notStarted(let message) = termination {
            self.termination = .notStarted(message: boundedUTF8(message, to: StagefrightLimits.reasonBytes))
        } else {
            self.termination = termination
        }
        self.outputCaptured = outputCaptured
        self.stdout = outputCaptured == false ? "" : boundedUTF8(stdout, to: StagefrightLimits.outputBytes)
        self.stderr = outputCaptured == false ? "" : boundedUTF8(stderr, to: StagefrightLimits.outputBytes)
        self.stdoutTruncated = outputCaptured != false && (stdoutTruncated || self.stdout.utf8.count < stdout.utf8.count)
        self.stderrTruncated = outputCaptured != false && (stderrTruncated || self.stderr.utf8.count < stderr.utf8.count)
    }

    public var succeeded: Bool { termination == .exited(status: 0) }

    var bounded: Self {
        Self(
            termination: termination,
            stdout: stdout,
            stderr: stderr,
            stdoutTruncated: stdoutTruncated,
            stderrTruncated: stderrTruncated,
            outputCaptured: outputCaptured
        )
    }
}

public enum RequestCompletion: Codable, Equatable, Sendable {
    case execution(ExecutionResult)
    case denied(reason: String?)
    case outcomeUnknown
}

public struct RequestResult: Codable, Equatable, Identifiable, Sendable {
    public internal(set) var grantAccepted: Bool?
    public let id: UUID
    public let state: RequestState
    public let completion: RequestCompletion?
}

public struct ExecutionClaim: Equatable, Sendable {
    public let request: RequestSnapshot
    public let claimID: UUID
}

public enum ScoreRisk: String, Codable, Equatable, Sendable {
    case low, medium, high
}

public enum ScoreRecommendation: String, Codable, Equatable, Sendable {
    case approve, deny, review
}

public enum ScoreKind: Hashable, Sendable {
    case automatic, secondOpinion
}

public struct RequestScore: Codable, Equatable, Sendable {
    public let risk: ScoreRisk
    public let recommendation: ScoreRecommendation
    public let rationale: String?
    public let denialReason: String?

    public init(
        risk: ScoreRisk, recommendation: ScoreRecommendation, rationale: String? = nil, denialReason: String? = nil
    ) {
        self.risk = risk
        self.recommendation = recommendation
        self.rationale = rationale
        self.denialReason = denialReason
    }
}

public enum ScoreCompletion: Codable, Equatable, Sendable {
    case scored(RequestScore)
    case failed(message: String)

    var bounded: Self {
        switch self {
        case .scored(let score):
            .scored(RequestScore(
                risk: score.risk,
                recommendation: score.recommendation,
                rationale: score.rationale.map { boundedUTF8($0, to: StagefrightLimits.reasonBytes) },
                denialReason: score.denialReason.map { boundedUTF8($0, to: StagefrightLimits.reasonBytes) }
            ))
        case .failed(let message):
            .failed(message: boundedUTF8(message, to: StagefrightLimits.reasonBytes))
        }
    }
}

public struct ScoreAttempt: Equatable, Sendable {
    public let requestID: UUID
    public let revision: Int
}

public struct ScoreState: Equatable, Sendable {
    public let revision: Int
    public let completion: ScoreCompletion?
    public let model: String?
    public let denialSuggestion: String?

    public var isPending: Bool { revision > 0 && completion == nil }
    public var assessment: RequestScore? {
        guard case .scored(let assessment) = completion else { return nil }
        return assessment
    }
}

public struct RequestRecord: Equatable, Identifiable, Sendable {
    public let request: RequestSnapshot
    public let state: RequestState
    public let completion: RequestCompletion?
    public let score: ScoreState
    public let automaticScore: ScoreState

    public internal(set) var approvalRuleID: UUID?

    public var id: UUID { request.id }
    public var result: RequestResult {
        let accepted = request.grantMode != nil && state != .pending ? approvalRuleID != nil : nil
        return RequestResult(grantAccepted: accepted, id: id, state: state, completion: completion)
    }
}

public enum RequestStoreError: Error, Equatable, LocalizedError, Sendable {
    case invalidBinding(String)
    case invalidRequest(String)
    case unknownBinding
    case noBindingForCommand
    case ambiguousBinding([String])
    case commandNotExecutable
    case invalidReceipt
    case receiptConflict
    case requestNotFound
    case reviewChanged
    case bindingChanged
    case unsupportedSchema(Int)
    case corruptStorage
    case storage(code: Int32, message: String)
    case randomnessUnavailable(Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidBinding(let message), .invalidRequest(let message): message
        case .unknownBinding: "The binding does not exist or is retired."
        case .noBindingForCommand:
            "No binding covers this command. Name a binding and give the command’s absolute path to run it with that binding."
        case .commandNotExecutable: "Select an existing, executable file for the command."
        case .ambiguousBinding(let bindings):
            "Several bindings cover this command. Name one of them: \(bindings.joined(separator: ", "))."
        case .invalidReceipt: "The receipt must be 64 lowercase hexadecimal characters."
        case .receiptConflict: "The receipt is already assigned to a different submission."
        case .requestNotFound: "No request matches this receipt."
        case .bindingChanged: "The binding changed or was removed. Ask the agent to resubmit."
        case .reviewChanged: "The request changed after it was shown. Review it again before approving."
        case .unsupportedSchema(let version): "The request database uses unsupported schema \(version)."
        case .corruptStorage: "The request database contains an invalid record."
        case .storage(_, let message): "Request database error. \(message)"
        case .randomnessUnavailable: "Could not generate a secure random receipt."
        }
    }
}

func boundedUTF8(_ value: String, to limit: Int) -> String {
    let bytes = value.utf8
    guard bytes.count > limit else { return value }
    var end = bytes.index(bytes.startIndex, offsetBy: limit)
    while bytes[end] & 0xC0 == 0x80 {
        bytes.formIndex(before: &end)
    }
    return String(decoding: bytes[..<end], as: UTF8.self)
}
