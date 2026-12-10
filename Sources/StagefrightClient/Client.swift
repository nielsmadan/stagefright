import Foundation
import StagefrightCore

struct ClientError: Codable {
    let code: String
    let message: String
}

struct ClientReply: Encodable {
    let id: UUID?
    let state: RequestState?
    let completion: RequestCompletion?
    let receipt: String?
    let error: ClientError?

    init(_ result: RequestResult, receipt: String?) {
        id = result.id
        state = result.state
        completion = receipt == nil ? result.completion : nil
        self.receipt = receipt
        error = nil
    }

    init(error: ClientError, receipt: String? = nil) {
        id = nil
        state = nil
        completion = nil
        self.receipt = receipt
        self.error = error
    }
}

struct Client {
    let send: (IPCRequest) throws -> IPCResponse

    init(environment: [String: String]) {
        send = { request in
            let paths = try StagefrightPaths.configured(environment: environment)
            return try UnixSocketClient(socketURL: paths.socket).request(request)
        }
    }

    init(send: @escaping (IPCRequest) throws -> IPCResponse) {
        self.send = send
    }

    func submit(
        binding: String, arguments: [String], directory: String, reason: String, receipt: String?,
        threadID: UUID? = nil, codexEnvironment: CodexRoutingEnvironment? = nil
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
        return reply(to: .submit(SubmitRequest(
            binding: binding, arguments: arguments, directory: directory, reason: reason, receipt: token,
            codexThreadID: threadID, codexEnvironment: codexEnvironment
        )), receipt: token)
    }

    func result(receipt: String) -> ClientReply {
        reply(to: .result(receipt: receipt))
    }

    private func reply(to request: IPCRequest, receipt: String? = nil) -> ClientReply {
        do {
            switch try send(request) {
            case .success(let result):
                return ClientReply(result, receipt: receipt)
            case .failure(let failure):
                return ClientReply(error: ClientError(code: failure.code.rawValue, message: failure.message), receipt: receipt)
            }
        } catch SocketTransportError.invalidFrameSize {
            return ClientReply(error: ClientError(
                code: "invalidRequest", message: "The encoded request exceeds the Stagefright IPC limit."
            ), receipt: receipt)
        } catch {
            return ClientReply(error: ClientError(
                code: "unavailable", message: "Could not reach Stagefright. Check that the app is running and uses the same state directory."
            ), receipt: receipt)
        }
    }
}

func clientJSON(_ reply: ClientReply) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(reply)
}
