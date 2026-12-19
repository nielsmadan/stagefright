import Darwin
import Foundation
import StagefrightCore
import Synchronization

public struct TerminalLauncher: Sendable {
    let helper: PinnedExecutable
    let helperSize: off_t
    let open: @Sendable (URL, @escaping @Sendable (Bool) -> Void) -> Void

    public init(helperURL: URL, open: @escaping @Sendable (URL, @escaping @Sendable (Bool) -> Void) -> Void) throws {
        let checked = try CheckedExecutable(helperURL.resolvingSymlinksInPath().path)
        self.helper = checked.pinned
        self.helperSize = checked.byteCount
        self.open = open
    }
}

final class InteractiveTerminal {
    let connection: TerminalConnection
    let controller: OwnedDescriptor
    let device: OwnedDescriptor
    let helper: CheckedExecutable
    let terminalType: String
    private let handoff: PrivateCommandHome

    init(launcher: TerminalLauncher, directory parent: URL, timeout: Duration, check: () throws -> Void) throws {
        try check()
        let handoff = try PrivateCommandHome(parent: parent, prefix: "tty")
        var prepared = false
        defer { if !prepared { handoff.remove() } }
        let directory = URL(fileURLWithPath: handoff.path, isDirectory: true)
        let helperURL = directory.appendingPathComponent("relay")
        self.helper = try Self.copyHelper(launcher, to: helperURL)
        let socket = directory.appendingPathComponent("s")
        let listener = try TerminalListener(socketURL: socket)
        let ticket = try RequestReceipt.generate()
        let ticketFile = directory.appendingPathComponent("attachment.key")
        try Self.writeFile(ticketFile, contents: Data(ticket.utf8), mode: 0o600)
        let script = directory.appendingPathComponent("Stagefright.command")
        try Self.writeScript(script, helper: helper.path, socket: socket.path, ticketFile: ticketFile.path)
        let failed = Mutex(false)
        func checkAttachment() throws {
            try check()
            if failed.withLock({ $0 }) { throw CredentialBrokerError.terminalUnavailable }
        }
        try checkAttachment()
        let deadline = ContinuousClock.now.advanced(by: timeout)
        launcher.open(script) { opened in
            if !opened { failed.withLock { $0 = true } }
        }
        do {
            self.connection = try listener.accept(ticket: ticket, until: deadline, check: checkAttachment)
            var controllerFD: Int32 = -1
            var deviceFD: Int32 = -1
            var size = connection.greeting.size
            guard openpty(&controllerFD, &deviceFD, nil, nil, &size) == 0 else {
                throw CredentialBrokerError.launch(errno)
            }
            self.controller = OwnedDescriptor(controllerFD)
            self.device = OwnedDescriptor(deviceFD)
            try controller.configureForSpawn()
            try device.configureForSpawn()
            guard fchmod(device.fd, 0o600) == 0 else { throw CredentialBrokerError.launch(errno) }
            try connection.attachTerminal(controller.fd, until: deadline, check: checkAttachment)
        } catch SocketTransportError.timedOut {
            throw CredentialBrokerError.terminalAttachmentTimedOut
        } catch SocketTransportError.disconnected {
            throw CredentialBrokerError.terminalCancelled
        }
        self.terminalType = Self.selectTerminalType(connection.greeting.term, available: Self.systemTerminfoExists)
        try FileManager.default.removeItem(at: ticketFile)
        try FileManager.default.removeItem(at: script)
        self.handoff = handoff
        prepared = true
    }

    deinit { handoff.remove() }

    private static func copyHelper(_ launcher: TerminalLauncher, to url: URL) throws -> CheckedExecutable {
        let descriptor = Darwin.open(launcher.helper.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw CredentialBrokerError.terminalHelperChanged }
        let source = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? source.close() }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG,
              attributes.st_size == launcher.helperSize else { throw CredentialBrokerError.terminalHelperChanged }
        let destination = try createFile(url, mode: 0o700)
        defer { try? destination.close() }
        var remaining = launcher.helperSize
        while remaining > 0 {
            guard let bytes = try source.read(upToCount: min(64 * 1024, Int(remaining))), !bytes.isEmpty else {
                throw CredentialBrokerError.terminalHelperChanged
            }
            try destination.write(contentsOf: bytes)
            remaining -= off_t(bytes.count)
        }
        let copy = try CheckedExecutable(url.path)
        guard copy.sha256 == launcher.helper.sha256 else { throw CredentialBrokerError.terminalHelperChanged }
        return copy
    }

    static func selectTerminalType(_ proposed: String, available: (String) -> Bool) -> String {
        let term = TerminalGreeting.normalizedTerm(proposed)
        return available(term) ? term : "xterm-256color"
    }

    private static func systemTerminfoExists(_ term: String) -> Bool {
        guard let first = term.utf8.first else { return false }
        let locations = [String(format: "%02x", first), String(UnicodeScalar(first))]
        return locations.contains { location in
            var attributes = stat()
            return stat("/usr/share/terminfo/\(location)/\(term)", &attributes) == 0 && attributes.st_mode & S_IFMT == S_IFREG
        }
    }

    private static func writeScript(_ url: URL, helper: String, socket: String, ticketFile: String) throws {
        let arguments = [helper, "--internal-terminal-relay", socket, ticketFile].map {
            "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        let content = Data(("#!/bin/sh\nexec " + arguments.joined(separator: " ") + "\n").utf8)
        try writeFile(url, contents: content, mode: 0o700)
    }

    private static func writeFile(_ url: URL, contents: Data, mode: mode_t) throws {
        let file = try createFile(url, mode: mode)
        defer { try? file.close() }
        try file.write(contentsOf: contents)
    }

    private static func createFile(_ url: URL, mode: mode_t) throws -> FileHandle {
        let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard descriptor >= 0 else { throw CredentialBrokerError.launch(errno) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard fchmod(descriptor, mode) == 0 else { throw CredentialBrokerError.launch(errno) }
        return file
    }
}
