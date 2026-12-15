import Foundation
import StagefrightCore

struct ClientError: Codable {
    let code: String
    let message: String
}

struct ClientReply: Encodable {
    private(set) var bindings: [BindingSummary]?
    private(set) var nextCursor: String?
    let id: UUID?
    let state: RequestState?
    let completion: RequestCompletion?
    private(set) var grantAccepted: Bool?
    var grantHandle: String?
    let receipt: String?
    let error: ClientError?

    init(_ result: RequestResult, receipt: String?) {
        self.grantAccepted = result.grantAccepted
        self.id = result.id
        self.state = result.state
        self.completion = receipt == nil ? result.completion : nil
        self.receipt = receipt
        self.error = nil
    }

    init(_ page: BindingPage) {
        self.bindings = page.bindings
        self.nextCursor = page.nextCursor
        self.id = nil
        self.state = nil
        self.completion = nil
        self.receipt = nil
        self.error = nil
    }

    init(error: ClientError, receipt: String? = nil) {
        self.id = nil
        self.state = nil
        self.completion = nil
        self.receipt = receipt
        self.error = error
    }
}

struct Client {
    let send: (IPCRequest) throws -> IPCResponse

    init(environment: [String: String]) {
        self.send = { request in
            let paths = try StagefrightPaths.configured(environment: environment)
            return try UnixSocketClient(socketURL: paths.socket).request(request)
        }
    }

    init(send: @escaping (IPCRequest) throws -> IPCResponse) {
        self.send = send
    }

    func submit(
        binding: String?, command: String? = nil, arguments: [String], directory: String, reason: String, receipt: String?,
        grantMode: GrantMode? = nil, grantHandle: String? = nil, grantKey: String? = nil, threadID: UUID? = nil, sessionKey: String? = nil,
        codexEnvironment: CodexRoutingEnvironment? = nil
    ) -> ClientReply {
        let token: String
        do {
            token = try receipt ?? RequestReceipt.generate()
        } catch {
            return ClientReply(error: ClientError(code: "receiptUnavailable", message: "Could not generate a secure receipt."))
        }
        guard RequestReceipt.isValid(token) else {
            return ClientReply(error: ClientError(
                code: "invalidRequest", message: "The receipt must be 64 lowercase hexadecimal characters."
            ))
        }
        guard grantMode == nil || grantHandle == nil else {
            return ClientReply(error: ClientError(code: "invalidRequest", message: "Request a new grant or use an existing handle."))
        }
        guard grantKey == nil || grantMode != nil else {
            return ClientReply(error: ClientError(code: "invalidRequest", message: "Use a grant key only when requesting a grant."))
        }
        let handle: String?
        do {
            handle = grantMode == nil ? grantHandle : try grantKey ?? RequestReceipt.generate()
        } catch {
            return ClientReply(error: ClientError(code: "receiptUnavailable", message: "Could not generate a secure grant handle."))
        }
        var response = reply(to: .submit(SubmitRequest(
            binding: binding, command: command, arguments: arguments, directory: directory, reason: reason, receipt: token,
            codexThreadID: threadID, codexEnvironment: codexEnvironment, sessionKey: sessionKey, grantMode: grantMode, grantHandle: handle
        )), receipt: token)
        if grantMode != nil, response.error == nil || response.error?.code == "unavailable" { response.grantHandle = handle }
        return response
    }

    func listBindings(after cursor: String?) -> ClientReply {
        reply(to: .listBindings(after: cursor))
    }

    func result(receipt: String) -> ClientReply {
        reply(to: .result(receipt: receipt))
    }

    private func reply(to request: IPCRequest, receipt: String? = nil) -> ClientReply {
        do {
            switch (request, try send(request)) {
            case (.listBindings, .catalog(let page)):
                return ClientReply(page)
            case (.submit, .success(let result)), (.result, .success(let result)):
                return ClientReply(result, receipt: receipt)
            case (.listBindings, .failure(let failure)) where failure.code == .malformedRequest
                && failure.message == "Only submit and result are supported.":
                return ClientReply(error: ClientError(code: "unsupportedMethod",
                                                      message: "Open the updated Stagefright app to discover bindings."))
            case (.submit(let submission), .failure(let failure)) where submission.grantHandle != nil
                && failure.code == .malformedRequest && failure.message == "The message contains unsupported fields.":
                return ClientReply(error: ClientError(code: "unsupportedFeature",
                                                      message: "Open the updated Stagefright app to use temporary grants."),
                                   receipt: receipt)
            case (.submit(let submission), .failure(let failure)) where submission.sessionKey != nil
                && failure.code == .malformedRequest && failure.message == "The message contains unsupported fields.":
                return ClientReply(error: ClientError(code: "unsupportedFeature",
                                                      message: "Open the updated Stagefright app to submit a paired session request."),
                                   receipt: receipt)
            case (.submit(let submission), .failure(let failure)) where submission.command != nil
                && failure.code == .malformedRequest && failure.message == "The message contains unsupported fields.":
                return ClientReply(error: ClientError(code: "unsupportedFeature",
                                                      message: "Open the updated Stagefright app to run other commands."),
                                   receipt: receipt)
            case (_, .failure(let failure)):
                return ClientReply(error: ClientError(code: failure.code.rawValue, message: failure.message), receipt: receipt)
            case (.listBindings, .success), (.submit, .catalog), (.result, .catalog):
                return ClientReply(error: ClientError(code: "invalidResponse", message: "Unexpected Stagefright reply."), receipt: receipt)
            }
        } catch SocketTransportError.invalidFrameSize {
            return ClientReply(error: ClientError(
                code: "invalidRequest", message: "The encoded request exceeds the Stagefright IPC limit."
            ), receipt: receipt)
        } catch {
            return ClientReply(error: ClientError(
                code: "unavailable",
                message: "Could not reach Stagefright. Check that the app is running and uses the same state directory."
            ), receipt: receipt)
        }
    }
}

func clientJSON(_ reply: ClientReply) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(reply)
}
