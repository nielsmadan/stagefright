import Foundation

public enum IPCRequest: Codable, Equatable, Sendable {
    public static let protocolVersion = 1

    case submit(SubmitRequest)
    case result(receipt: String)
    case listBindings(after: String?)

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: IPCKey.self)
        try checkVersion(fields)
        switch try fields.decode(String.self, forKey: "method") {
        case "submit":
            try checkFields(fields, allowed: ["version", "method", "binding", "command", "arguments", "directory",
                                              "reason", "receipt", "codexThreadId", "codexEnvironment", "sessionKey", "grantMode",
                                              "grantHandle",
                                              "interactive"])
            if fields.contains("codexEnvironment"), try !fields.decodeNil(forKey: "codexEnvironment") {
                let context = try fields.nestedContainer(keyedBy: IPCKey.self, forKey: "codexEnvironment")
                try checkFields(context, allowed: ["home", "codexHome"])
            }
            self = .submit(try SubmitRequest(from: decoder))
        case "list_bindings":
            try checkFields(fields, allowed: ["version", "method", "cursor"])
            self = .listBindings(after: try fields.decodeIfPresent(String.self, forKey: "cursor"))
        case "result":
            try checkFields(fields, allowed: ["version", "method", "receipt"])
            self = .result(receipt: try fields.decode(String.self, forKey: "receipt"))
        default:
            throw IPCFailure(code: .malformedRequest, message: "Unknown Stagefright IPC method.")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: IPCKey.self)
        try fields.encode(Self.protocolVersion, forKey: "version")
        switch self {
        case .submit(let request):
            try fields.encode("submit", forKey: "method")
            try fields.encodeIfPresent(request.binding, forKey: "binding")
            try fields.encodeIfPresent(request.command, forKey: "command")
            try fields.encode(request.arguments, forKey: "arguments")
            try fields.encode(request.directory, forKey: "directory")
            try fields.encode(request.reason, forKey: "reason")
            try fields.encode(request.receipt, forKey: "receipt")
            try fields.encodeIfPresent(request.codexThreadID, forKey: "codexThreadId")
            try fields.encodeIfPresent(request.grantMode, forKey: "grantMode")
            try fields.encodeIfPresent(request.grantHandle, forKey: "grantHandle")
            try fields.encodeIfPresent(request.sessionKey, forKey: "sessionKey")
            try fields.encodeIfPresent(request.codexEnvironment, forKey: "codexEnvironment")
            if request.interactive == true { try fields.encode(true, forKey: "interactive") }
        case .listBindings(let cursor):
            try fields.encode("list_bindings", forKey: "method")
            try fields.encodeIfPresent(cursor, forKey: "cursor")
        case .result(let receipt):
            try fields.encode("result", forKey: "method")
            try fields.encode(receipt, forKey: "receipt")
        }
    }
}

public enum IPCResponse: Codable, Equatable, Sendable {
    case success(RequestResult)
    case catalog(BindingPage)
    case failure(IPCFailure)

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: IPCKey.self)
        try checkVersion(fields)
        try checkFields(fields, allowed: ["version", "result", "catalog", "error"])
        switch (fields.contains("result"), fields.contains("catalog"), fields.contains("error")) {
        case (true, false, false):
            self = .success(try fields.decode(RequestResult.self, forKey: "result"))
        case (false, true, false):
            self = .catalog(try fields.decode(BindingPage.self, forKey: "catalog"))
        case (false, false, true):
            self = .failure(try fields.decode(IPCFailure.self, forKey: "error"))
        default:
            throw IPCFailure(code: .malformedRequest, message: "Expected exactly one result, catalog or error.")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: IPCKey.self)
        try fields.encode(IPCRequest.protocolVersion, forKey: "version")
        switch self {
        case .catalog(let page): try fields.encode(page, forKey: "catalog")
        case .success(let result): try fields.encode(result, forKey: "result")
        case .failure(let failure): try fields.encode(failure, forKey: "error")
        }
    }
}

public struct IPCFailure: Codable, Equatable, Error, LocalizedError, Sendable {
    public enum Code: String, Codable, Equatable, Sendable {
        case malformedRequest, unsupportedVersion, invalidRequest, unknownBinding, ambiguousBinding, receiptConflict
        case requestNotFound, internalError
    }

    public let code: Code
    public let message: String

    public init(code: Code, message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? { message }
}

public struct RequestService: Sendable {
    private let store: RequestStore
    private let inspectDirectory: @Sendable (String) throws -> DirectoryInspection
    private let inspectExecutable: @Sendable (String) throws -> PinnedExecutable

    private let onAutoApproval: (@Sendable (RequestSnapshot, ApprovalRule) -> Void)?

    public init(
        store: RequestStore,
        onAutoApproval: (@Sendable (RequestSnapshot, ApprovalRule) -> Void)? = nil,
        inspectExecutable: @escaping @Sendable (String) throws -> PinnedExecutable,
        inspectDirectory: @escaping @Sendable (String) throws -> DirectoryInspection
    ) {
        self.store = store
        self.onAutoApproval = onAutoApproval
        self.inspectExecutable = inspectExecutable
        self.inspectDirectory = inspectDirectory
    }

    public func handle(_ request: IPCRequest) -> IPCResponse {
        do {
            switch request {
            case .listBindings(let cursor): return .catalog(try store.bindingPage(after: cursor))
            case .submit(let submission):
                return .success(try submit(submission))
            case .result(let receipt):
                return .success(try store.result(receipt: receipt))
            }
        } catch let error as RequestStoreError {
            let code: IPCFailure.Code = switch error {
            case .invalidRequest, .invalidReceipt, .commandNotExecutable: .invalidRequest
            case .unknownBinding, .noBindingForCommand: .unknownBinding
            case .ambiguousBinding: .ambiguousBinding
            case .receiptConflict: .receiptConflict
            case .requestNotFound: .requestNotFound
            default: .internalError
            }
            if code != .internalError {
                return .failure(IPCFailure(code: code, message: error.localizedDescription))
            }
            return .failure(Self.internalError)
        } catch {
            return .failure(Self.internalError)
        }
    }

    private func submit(_ submission: SubmitRequest) throws -> RequestResult {
        if let previous = try store.existingSubmission(submission) { return previous }
        let directory: DirectoryInspection
        let command: CommandInspection?
        do {
            if let binding = submission.binding, try store.binding(binding) == nil {
                throw RequestStoreError.unknownBinding
            }
            directory = try inspectDirectory(submission.directory)
            command = try submission.command.flatMap { path in
                try path.hasPrefix("/") ? CommandInspection(command: path, executable: inspectExecutable(path)) : nil
            }
        } catch {
            if let previous = try store.existingSubmission(submission) { return previous }
            throw error
        }
        return try store.submit(submission, workingDirectoryIdentity: directory.identity,
                                effectiveDirectory: directory.effectivePath, inspectedCommand: command, onAutoApproval: onAutoApproval)
    }

    private static let internalError = IPCFailure(code: .internalError, message: "Stagefright could not process the request.")
}

private struct IPCKey: CodingKey, ExpressibleByStringLiteral {
    let stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue _: Int) { nil }
    init(stringLiteral value: String) { self.init(stringValue: value) }
}

private func checkVersion(_ fields: KeyedDecodingContainer<IPCKey>) throws {
    guard try fields.decode(Int.self, forKey: "version") == IPCRequest.protocolVersion else {
        throw IPCFailure(code: .unsupportedVersion, message: "Unsupported Stagefright IPC version.")
    }
}

private func checkFields(_ fields: KeyedDecodingContainer<IPCKey>, allowed: Set<String>) throws {
    guard fields.allKeys.allSatisfy({ allowed.contains($0.stringValue) }) else {
        throw IPCFailure(code: .malformedRequest, message: "The message contains unsupported fields.")
    }
}
