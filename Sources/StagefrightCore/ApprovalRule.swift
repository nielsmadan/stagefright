import CryptoKit
import Foundation

public struct ApprovalSession: Codable, Equatable, Sendable {
    public let threadID: UUID
    public let keyFingerprint: Data

    public func confirms(keyFile: URL) throws -> Bool {
        let key = try SessionKeyFile.read(path: keyFile.path)
        return keyFingerprint == RequestReceipt.digest(key)
    }

    init?(threadID: UUID?, key: String?) {
        guard let threadID, let key, RequestReceipt.isValid(key) else { return nil }
        self.threadID = threadID
        self.keyFingerprint = RequestReceipt.digest(key)
    }
}

public enum ApprovalMatch: Codable, Sendable {
    case exact([String])
    case regex(String)
}

public protocol ApprovalRuleAuthority: Sendable {
    func grant(_ rule: ApprovalRule) throws
    func permits(_ rule: ApprovalRule) throws -> Bool
    func revoke(_ rule: ApprovalRule) throws
}

public struct ApprovalRule: Identifiable, Codable, Sendable {
    public private(set) var id: UUID
    public let binding: BindingVersion
    public var bindingID: String { binding.id }
    public var revision: Int { binding.revision }

    public let executable: PinnedExecutable
    public let startedAs: String?
    public let directory: String
    public let directoryIdentity: WorkingDirectoryIdentity
    public let session: ApprovalSession?
    public private(set) var temporary: TemporaryGrant?
    public let match: ApprovalMatch

    public func fingerprint() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Data(SHA256.hash(data: try encoder.encode(self)))
    }

    func hasSamePolicy(as other: ApprovalRule) throws -> Bool {
        var candidate = self
        candidate.id = other.id
        return try candidate.fingerprint() == other.fingerprint()
    }

    init(request: RequestSnapshot, regex: String?, thisSession: Bool) throws {
        guard !request.interactive else {
            throw RequestStoreError.invalidRequest("Interactive commands require one-time review.")
        }
        if thisSession, request.approvalSession == nil {
            throw RequestStoreError.invalidRequest("A session key and Codex thread ID are required.")
        }
        self.id = UUID()
        self.binding = request.binding
        self.executable = request.executable
        self.startedAs = request.startedAs
        self.directory = request.effectiveDirectory ?? request.directory
        self.directoryIdentity = request.workingDirectoryIdentity
        self.session = thisSession ? request.approvalSession : nil
        if let regex {
            guard try Self.regexMatches(regex, command: Self.command(request)) else {
                throw RequestStoreError.invalidRequest("The expression must match the full reviewed command.")
            }
            self.match = .regex(regex)
        } else {
            self.match = .exact(request.arguments)
        }
    }

    init(granting request: RequestSnapshot, at date: Date) throws {
        guard let mode = request.grantMode, let digest = request.grantHandleDigest else { throw RequestStoreError.reviewChanged }
        try self.init(request: request, regex: nil, thisSession: request.approvalSession != nil)
        self.temporary = try TemporaryGrant(handleDigest: digest, mode: mode, at: date)
    }

    func matches(_ request: RequestSnapshot, command: String) -> Bool {
        guard !request.interactive, binding == request.binding,
              executable == request.executable,
              startedAs.map({ Data($0.utf8) }) == request.startedAs.map({ Data($0.utf8) }),
              directory.utf8.elementsEqual((request.effectiveDirectory ?? request.directory).utf8),
              directoryIdentity == request.workingDirectoryIdentity,
              session == nil || session == request.approvalSession else { return false }
        switch match {
        case .exact(let arguments):
            return arguments.elementsEqual(request.arguments) { $0.utf8.elementsEqual($1.utf8) }
        case .regex(let pattern):
            return (try? Self.regexMatches(pattern, command: command)) == true
        }
    }

    public var pattern: String {
        switch match {
        case .exact(let arguments): Self.command(name: startedAs ?? executable.name, arguments: arguments)
        case .regex(let pattern): pattern
        }
    }

    public static func command(_ request: RequestSnapshot) -> String {
        command(name: request.startedAs ?? request.executable.name, arguments: request.arguments)
    }

    package static func command(name: String, arguments: [String]) -> String {
        let hex = Array("0123456789ABCDEF".utf8)
        return ([name] + arguments).map { argument in
            if argument.isEmpty { return "''" }
            var bytes = [UInt8]()
            bytes.reserveCapacity(argument.utf8.count)
            for byte in argument.utf8 {
                switch byte {
                case 48 ... 57, 65 ... 90, 97 ... 122, 45, 46, 47, 58, 61, 64, 95:
                    bytes.append(byte)
                default:
                    bytes.append(contentsOf: [92, 120, hex[Int(byte >> 4)], hex[Int(byte & 15)]])
                }
            }
            return String(decoding: bytes, as: UTF8.self)
        }.joined(separator: " ")
    }

    public static func regexMatches(_ pattern: String, command: String) throws -> Bool {
        guard !pattern.isEmpty, pattern.utf8.count <= 2048 else {
            throw RequestStoreError.invalidRequest("Use an expression of 1–2048 UTF-8 bytes.")
        }
        _ = try NSRegularExpression(pattern: pattern)
        let regex = try NSRegularExpression(pattern: "\\A(?:\(pattern))\\z")
        let full = NSRange(command.startIndex..., in: command)
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(30))
        var matched = false
        regex.enumerateMatches(in: command, options: [.anchored, .reportProgress], range: full) { result, _, stop in
            if ContinuousClock.now >= deadline { stop.pointee = true }
            else if let result { matched = result.range == full; stop.pointee = true }
        }
        return matched
    }
}
