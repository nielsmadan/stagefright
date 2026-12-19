import CStagefrightTerminal
import Darwin
import Foundation

package struct TerminalGreeting: Codable, Sendable {
    static let maximumFrameBytes = 1024
    let ticket: String
    let rows: UInt16
    let columns: UInt16
    let pixelWidth: UInt16
    let pixelHeight: UInt16
    package let term: String

    package var size: winsize {
        winsize(ws_row: rows == 0 ? 24 : rows, ws_col: columns == 0 ? 80 : columns,
                ws_xpixel: pixelWidth, ws_ypixel: pixelHeight)
    }

    package static func normalizedTerm(_ term: String) -> String {
        guard (1 ... 128).contains(term.utf8.count), term.utf8.allSatisfy({
            (65 ... 90).contains($0) || (97 ... 122).contains($0) || (48 ... 57).contains($0)
                || [45, 46, 95, 43].contains($0)
        }) else { return "xterm-256color" }
        return term
    }
}

package enum TerminalRelayEvent: Equatable {
    case idle, ready, finished, disconnected
}

package final class TerminalConnection {
    private let descriptor: Int32
    package let greeting: TerminalGreeting

    init(descriptor: Int32, greeting: TerminalGreeting) {
        self.descriptor = descriptor
        self.greeting = greeting
    }

    deinit { close(descriptor) }

    package var peerDisconnected: Bool {
        var byte: UInt8 = 0
        let count = recv(descriptor, &byte, 1, MSG_PEEK)
        return count == 0 || (count < 0 && errno != EINTR && errno != EAGAIN)
    }

    package func attachTerminal(_ controller: Int32, until deadline: ContinuousClock.Instant, check: () throws -> Void) throws {
        let sendDeadline = try SocketDeadline(timeout: remainingSeconds(until: deadline, maximum: 5))
        while true {
            try check()
            try sendDeadline.wait(for: POLLOUT, on: descriptor)
            let status = sf_send_terminal_descriptor(descriptor, controller)
            if status == 0 { break }
            guard status == EINTR || status == EAGAIN else {
                throw SocketTransportError.systemCall("sendmsg", status)
            }
        }
        while ContinuousClock.now < deadline {
            try check()
            switch pollRelayEvent(waitMilliseconds: 50) {
            case .idle: continue
            case .ready:
                try check()
                guard ContinuousClock.now < deadline else { throw SocketTransportError.timedOut }
                return
            case .finished, .disconnected: throw SocketTransportError.disconnected
            }
        }
        throw SocketTransportError.timedOut
    }

    package func pollRelayEvent(waitMilliseconds: Int32 = 0) -> TerminalRelayEvent {
        var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        let ready = poll(&event, 1, waitMilliseconds)
        if ready == 0 || (ready < 0 && errno == EINTR) { return .idle }
        guard ready > 0 else { return .disconnected }
        var byte: UInt8 = 0
        let count = recv(descriptor, &byte, 1, 0)
        if count == 1, byte == UInt8(ascii: "R") { return .ready }
        if count == 1, byte == UInt8(ascii: "D") { return .finished }
        if count < 0, errno == EINTR || errno == EAGAIN { return .idle }
        return .disconnected
    }
}

package final class TerminalListener {
    private let listener: Listener

    package init(socketURL: URL) throws {
        self.listener = try Listener(socketURL: socketURL, backlog: 4)
    }

    deinit {
        listener.releaseEndpoint()
        close(listener.lock)
    }

    package func accept(ticket: String, until deadline: ContinuousClock.Instant, check: () throws -> Void) throws -> TerminalConnection {
        while ContinuousClock.now < deadline {
            try check()
            var event = pollfd(fd: listener.descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&event, 1, 50)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { throw SocketTransportError.systemCall("poll", errno) }
            let connection = Darwin.accept(listener.descriptor, nil, nil)
            if connection < 0, errno == EINTR || errno == EAGAIN { continue }
            guard connection >= 0 else { throw SocketTransportError.systemCall("accept", errno) }
            let greeting: TerminalGreeting?
            do {
                try configureSocket(connection)
                try verifyPeer(connection)
                let payload = try readFrame(from: connection, maximum: TerminalGreeting.maximumFrameBytes,
                                            deadline: SocketDeadline(timeout: remainingSeconds(until: deadline, maximum: 2)))
                greeting = try JSONDecoder().decode(TerminalGreeting.self, from: payload)
            } catch { greeting = nil }
            if let greeting, RequestReceipt.isValid(greeting.ticket),
               RequestReceipt.digest(greeting.ticket) == RequestReceipt.digest(ticket) {
                do {
                    try check()
                    guard ContinuousClock.now < deadline else { throw SocketTransportError.timedOut }
                    return TerminalConnection(descriptor: connection, greeting: greeting)
                } catch {
                    close(connection)
                    throw error
                }
            }
            close(connection)
        }
        throw SocketTransportError.timedOut
    }
}

private func remainingSeconds(until deadline: ContinuousClock.Instant, maximum: TimeInterval) throws -> TimeInterval {
    let remaining = ContinuousClock.now.duration(to: deadline)
    guard remaining > .zero else { throw SocketTransportError.timedOut }
    let parts = remaining.components
    return min(maximum, Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
}

package enum LocalTerminalRelay {
    package static func run(socketURL: URL, ticketFile: String, environment: [String: String]) throws {
        let ticket = try SessionKeyFile.read(path: ticketFile)
        var size = winsize()
        guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1,
              tcgetpgrp(STDIN_FILENO) == getpgrp(), sf_terminal_size(STDIN_FILENO, &size) == 0 else {
            throw SocketTransportError.systemCall("terminal", ENOTTY)
        }
        let greeting = TerminalGreeting(ticket: ticket, rows: size.ws_row, columns: size.ws_col,
                                        pixelWidth: size.ws_xpixel, pixelHeight: size.ws_ypixel,
                                        term: TerminalGreeting.normalizedTerm(environment["TERM"] ?? "xterm-256color"))
        let deadline = try SocketDeadline(timeout: 60)
        let descriptor = try connectVerifiedSocket(socketURL, deadline: deadline)
        defer { close(descriptor) }
        let payload = try JSONEncoder().encode(greeting)
        try checkSize(payload.count, maximum: TerminalGreeting.maximumFrameBytes)
        try writeFrame(payload, to: descriptor, deadline: deadline)
        var controller: Int32 = -1
        while true {
            try deadline.wait(for: POLLIN, on: descriptor)
            let status = sf_receive_terminal_descriptor(descriptor, &controller)
            if status == 0 { break }
            guard status == EINTR || status == EAGAIN else {
                throw SocketTransportError.systemCall("recvmsg", status)
            }
        }
        defer { close(controller) }
        let status = sf_relay_terminal(descriptor, controller)
        guard status == 0 else { throw SocketTransportError.systemCall("terminal relay", status) }
    }
}
