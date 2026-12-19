import Foundation
import StagefrightCore

public enum StagefrightCommand {
    public static func run(
        argc: Int32, argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
    ) -> Int32 {
        var arguments: [String] = []
        for index in 1 ..< max(1, Int(argc)) {
            guard let argument = argv[index], let value = String(validatingCString: argument) else {
                try? writeLine("stagefright: Argument \(index) is not valid UTF-8.", to: .standardError)
                return 2
            }
            arguments.append(value)
        }
        return run(arguments: arguments)
    }

    public static func run(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        workingDirectory: String = FileManager.default.currentDirectoryPath,
        input: FileHandle = .standardInput,
        output: FileHandle = .standardOutput,
        error: FileHandle = .standardError
    ) -> Int32 {
        let command: Command
        do {
            command = try Command(arguments: arguments, workingDirectory: workingDirectory)
        } catch let usage {
            try? writeLine("stagefright: \(usage.localizedDescription) Run stagefright --help.", to: error)
            return 2
        }
        let client = Client(environment: environment)
        do {
            switch command {
            case .help:
                try writeLine(help, to: output)
            case .receipt:
                try writeLine(RequestReceipt.generate(), to: output)
            case .submit(
                let binding,
                let command,
                let arguments,
                let directory,
                let reason,
                let receipt,
                let mode,
                let handle,
                let key,
                let interactive
            ):
                return try write(client.submit(
                    binding: binding, command: command, arguments: arguments, directory: directory, reason: reason,
                    receipt: receipt, grantMode: mode, grantHandle: handle, grantKey: key, interactive: interactive
                ), to: output)
            case .result(let receipt):
                return try write(client.result(receipt: receipt), to: output)
            case .mcp(let keyFile):
                let sessionKey = try keyFile.map { try SessionKeyFile.read(path: $0) }
                var server = MCPServer(client: client, environment: environment, sessionKey: sessionKey)
                try server.run(input: input, output: output)
            case .terminalRelay(let path, let ticketFile):
                try LocalTerminalRelay.run(socketURL: URL(fileURLWithPath: path), ticketFile: ticketFile, environment: environment)
            }
            return 0
        } catch let failure {
            try? writeLine("stagefright: \(failure.localizedDescription)", to: error)
            return 1
        }
    }

    private static let help = """
        Stagefright submits credentialed commands for local human review.

        Usage:
          stagefright submit (--binding ID | --command NAME|PATH | both) --reason TEXT
                             [--directory PATH] [--receipt TOKEN] [--interactive | --request-grant MODE [--grant-key KEY] | --grant-handle HANDLE] -- [ARG ...]
          stagefright result TOKEN
          stagefright receipt
          stagefright mcp [--session-key-file PATH]
          stagefright --help

        Submit returns JSON with a receipt and the current state without waiting for review.
        --interactive asks the reviewer to run the command in a local terminal. The receipt
        reports the outcome, and the terminal session stays local to the reviewer.
        Request until-success or a duration such as 5m or 6h. Reuse the returned grantHandle
        with a fresh receipt for each new attempt after approval. To replay a grant request,
        use its original receipt and pass its original handle as --grant-key.
        Everything after -- is an argument passed unchanged. Arguments must be valid UTF-8.
        --binding alone runs the binding’s own executable. --command alone picks the binding that
        covers that command. Both run the command with that binding’s credential; a command the
        binding does not cover must be an absolute path and is flagged for the reviewer.
        The default directory is the current one.
        Keep the receipt private and use it to look up the result. To retry a submission,
        reuse the receipt and all the original fields. `stagefright receipt` preallocates one.
        """

    private static func write(_ reply: ClientReply, to output: FileHandle) throws -> Int32 {
        try output.write(contentsOf: clientJSON(reply) + Data([10]))
        return reply.error == nil ? 0 : 1
    }
}

enum Command: Equatable {
    case help
    case receipt
    case submit(
        binding: String?,
        command: String?,
        arguments: [String],
        directory: String,
        reason: String,
        receipt: String?,
        grantMode: GrantMode? = nil,
        grantHandle: String? = nil,
        grantKey: String? = nil,
        interactive: Bool = false
    )
    case result(String)
    case mcp(keyFile: String?)
    case terminalRelay(socket: String, ticketFile: String)

    init(arguments: [String], workingDirectory: String) throws {
        guard let name = arguments.first else {
            self = .help
            return
        }
        let options = arguments.dropFirst()
        if (["help", "-h", "--help"].contains(name) && options.isEmpty)
            || (["submit", "receipt", "result", "mcp"].contains(name) && Array(options) == ["--help"]) {
            self = .help
            return
        }
        switch name {
        case "submit":
            var remaining = options
            var values: [String: String] = [:]
            var interactive = false
            while let flag = remaining.popFirst(), flag != "--" {
                if flag == "--interactive" {
                    guard !interactive else { throw Usage("Use --interactive only once.") }
                    interactive = true
                    continue
                }
                guard ["--binding", "--command", "--reason", "--directory", "--receipt", "--request-grant", "--grant-handle", "--grant-key"]
                    .contains(flag) else {
                    throw Usage("Use -- before command arguments.")
                }
                guard values[flag] == nil, let value = remaining.popFirst() else {
                    throw Usage("Each submit option takes one value and can only appear once.")
                }
                values[flag] = value
            }
            guard values["--binding"] != nil || values["--command"] != nil, let reason = values["--reason"] else {
                throw Usage("Submit requires --reason and at least one of --binding and --command.")
            }
            self = .submit(
                binding: values["--binding"], command: values["--command"], arguments: Array(remaining),
                directory: values["--directory"] ?? workingDirectory,
                reason: reason, receipt: values["--receipt"], grantMode: try values["--request-grant"].map(GrantMode.init),
                grantHandle: values["--grant-handle"], grantKey: values["--grant-key"], interactive: interactive
            )
        case "receipt" where options.isEmpty:
            self = .receipt
        case "result" where options.count == 1:
            self = .result(options[options.startIndex])
        case "mcp" where options.isEmpty:
            self = .mcp(keyFile: nil)
        case "mcp" where options.count == 2 && options.first == "--session-key-file":
            self = .mcp(keyFile: options.last)
        case "--internal-terminal-relay" where options.count == 2 && options.first?.hasPrefix("/") == true:
            self = .terminalRelay(socket: options[options.startIndex], ticketFile: options[options.index(after: options.startIndex)])
        case "result":
            throw Usage("Result requires one receipt.")
        default:
            throw Usage("Unknown command or unexpected arguments.")
        }
    }
}

private struct Usage: LocalizedError {
    let errorDescription: String?

    init(_ message: String) { self.errorDescription = message }
}

private func writeLine(_ value: String, to handle: FileHandle) throws {
    try handle.write(contentsOf: Data((value + "\n").utf8))
}
