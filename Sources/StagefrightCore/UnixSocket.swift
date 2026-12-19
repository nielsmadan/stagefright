import Darwin
import Dispatch
import Foundation

public enum SocketTransportError: Error, Equatable, LocalizedError, Sendable {
    case invalidConfiguration
    case pathTooLong
    case endpointInUse
    case unauthorizedPeer
    case timedOut
    case disconnected
    case invalidFrameSize(Int)
    case malformedResponse
    case systemCall(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration: "Invalid socket timeout or connection limit."
        case .pathTooLong: "The path is too long for a Unix socket."
        case .endpointInUse: "Another Stagefright endpoint is already running."
        case .unauthorizedPeer: "The socket peer is not the current user."
        case .timedOut: "The Stagefright socket timed out."
        case .disconnected: "The Stagefright socket disconnected before completing the frame."
        case .invalidFrameSize: "The Stagefright frame is empty or exceeds its size limit."
        case .malformedResponse: "The Stagefright socket returned an invalid response."
        case .systemCall(let operation, let code): "\(operation) failed. \(String(cString: strerror(code)))"
        }
    }
}

public struct UnixSocketClient: Sendable {
    public let socketURL: URL
    public let timeout: TimeInterval

    public init(socketURL: URL = StagefrightPaths.currentUser.socket, timeout: TimeInterval = 5) {
        self.socketURL = socketURL
        self.timeout = timeout
    }

    public func request(_ request: IPCRequest) throws -> IPCResponse {
        let payload = try JSONEncoder().encode(request)
        try checkSize(payload.count, maximum: StagefrightLimits.requestFrameBytes)
        let deadline = try SocketDeadline(timeout: timeout)
        let descriptor = try connectVerifiedSocket(socketURL, deadline: deadline)
        defer { close(descriptor) }
        try writeFrame(payload, to: descriptor, deadline: deadline)
        let response = try readFrame(from: descriptor, maximum: StagefrightLimits.responseFrameBytes, deadline: deadline)
        do {
            return try JSONDecoder().decode(IPCResponse.self, from: response)
        } catch {
            throw SocketTransportError.malformedResponse
        }
    }
}

public final class UnixSocketServer: Sendable {
    private let source: any DispatchSourceRead
    private let stopped: DispatchGroup

    public init(
        socketURL: URL = StagefrightPaths.currentUser.socket,
        timeout: TimeInterval = 5,
        maxConnections: Int = 8,
        beforeServing: @Sendable () throws -> Void = {},
        handler: @escaping @Sendable (IPCRequest) -> IPCResponse
    ) throws {
        guard (1 ... 32).contains(maxConnections) else { throw SocketTransportError.invalidConfiguration }
        _ = try SocketDeadline(timeout: timeout)
        let listener = try Listener(socketURL: socketURL, backlog: maxConnections)
        do {
            try beforeServing()
        } catch {
            listener.releaseEndpoint()
            close(listener.lock)
            throw error
        }

        let queue = DispatchQueue(label: "Stagefright.Socket.Listener")
        let connections = DispatchGroup()
        let slots = DispatchSemaphore(value: maxConnections)
        let stopped = DispatchGroup()
        stopped.enter()
        let source = DispatchSource.makeReadSource(fileDescriptor: listener.descriptor, queue: queue)
        source.setEventHandler {
            for _ in 0 ..< maxConnections {
                let descriptor = accept(listener.descriptor, nil, nil)
                guard descriptor >= 0 else { return }
                guard slots.wait(timeout: .now()) == .success else {
                    close(descriptor)
                    continue
                }
                let deadline: SocketDeadline
                do {
                    deadline = try SocketDeadline(timeout: timeout)
                    try configureSocket(descriptor)
                } catch {
                    close(descriptor)
                    slots.signal()
                    continue
                }
                connections.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer {
                        close(descriptor)
                        slots.signal()
                        connections.leave()
                    }
                    try? serve(descriptor, deadline: deadline, handler: handler)
                }
            }
        }
        source.setCancelHandler {
            listener.releaseEndpoint()
            connections.notify(queue: queue) {
                close(listener.lock)
                stopped.leave()
            }
        }
        self.source = source
        self.stopped = stopped
        source.resume()
    }

    public func stop() {
        source.cancel()
        stopped.wait()
    }

    public func stopAndWait() async {
        source.cancel()
        await withCheckedContinuation { continuation in
            stopped.notify(queue: .global()) { continuation.resume() }
        }
    }

    deinit { source.cancel() }
}

private func serve(
    _ descriptor: Int32,
    deadline: SocketDeadline,
    handler: @Sendable (IPCRequest) -> IPCResponse
) throws {
    try verifyPeer(descriptor)
    let payload = try readFrame(from: descriptor, maximum: StagefrightLimits.requestFrameBytes, deadline: deadline)
    let response: IPCResponse
    do {
        let request = try JSONDecoder().decode(IPCRequest.self, from: payload)
        response = handler(request)
    } catch let failure as IPCFailure {
        response = .failure(failure)
    } catch {
        response = .failure(IPCFailure(code: .malformedRequest, message: "Invalid Stagefright request."))
    }
    let encoded = try JSONEncoder().encode(response)
    try checkSize(encoded.count, maximum: StagefrightLimits.responseFrameBytes)
    try writeFrame(encoded, to: descriptor, deadline: deadline)
}

struct Listener: Sendable {
    let descriptor: Int32
    let lock: Int32
    let path: String
    let device: dev_t
    let inode: ino_t

    init(socketURL: URL, backlog: Int) throws {
        let address = try UnixSocketAddress(socketURL)
        try PrivateFiles.prepareDirectory(socketURL.deletingLastPathComponent())
        let lock = try PrivateFiles.openFile(socketURL.appendingPathExtension("lock"))
        var descriptor: Int32 = -1
        var bound = false
        do {
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                let code = errno
                if code == EWOULDBLOCK { throw SocketTransportError.endpointInUse }
                throw SocketTransportError.systemCall("flock", code)
            }
            try removeStaleEndpoint(address)
            descriptor = try openSocket()
            guard address.withPointer({ bind(descriptor, $0, $1) }) == 0 else {
                throw SocketTransportError.systemCall("bind", errno)
            }
            bound = true
            guard chmod(address.path, 0o600) == 0 else {
                throw SocketTransportError.systemCall("chmod", errno)
            }
            var attributes = stat()
            guard lstat(address.path, &attributes) == 0 else {
                throw SocketTransportError.systemCall("lstat", errno)
            }
            try PrivateFiles.verify(attributes, path: address.path, type: S_IFSOCK)
            guard listen(descriptor, Int32(backlog)) == 0 else {
                throw SocketTransportError.systemCall("listen", errno)
            }
            self.descriptor = descriptor
            self.lock = lock
            self.path = address.path
            self.device = attributes.st_dev
            self.inode = attributes.st_ino
        } catch {
            if bound { unlink(address.path) }
            if descriptor >= 0 { close(descriptor) }
            close(lock)
            throw error
        }
    }

    func releaseEndpoint() {
        close(descriptor)
        var attributes = stat()
        if lstat(path, &attributes) == 0, attributes.st_dev == device, attributes.st_ino == inode {
            unlink(path)
        }
    }
}

func removeStaleEndpoint(_ address: UnixSocketAddress) throws {
    var attributes = stat()
    guard lstat(address.path, &attributes) == 0 else {
        let code = errno
        if code == ENOENT { return }
        throw SocketTransportError.systemCall("lstat", code)
    }
    guard attributes.st_mode & S_IFMT == S_IFSOCK, attributes.st_uid == geteuid() else {
        throw StagefrightPathError.insecurePath(address.path)
    }
    let probe = try openSocket()
    defer { close(probe) }
    guard address.withPointer({ connect(probe, $0, $1) }) != 0 else {
        throw SocketTransportError.endpointInUse
    }
    let code = errno
    if code == EINPROGRESS || code == EAGAIN || code == EALREADY {
        throw SocketTransportError.endpointInUse
    }
    guard code == ECONNREFUSED || code == ENOENT else { throw SocketTransportError.systemCall("connect", code) }
    guard unlink(address.path) == 0 || errno == ENOENT else { throw SocketTransportError.systemCall("unlink", errno) }
}

struct UnixSocketAddress {
    let path: String
    private let address: sockaddr_un
    private let length: socklen_t

    init(_ url: URL) throws {
        let path = try PrivateFiles.checkedPath(url)
        var address = sockaddr_un()
        let bytes = path.utf8
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw SocketTransportError.pathTooLong
        }
        let length = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)! + bytes.count + 1
        address.sun_len = UInt8(length)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        self.path = path
        self.address = address
        self.length = socklen_t(length)
    }

    func withPointer<T>(_ operation: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        withUnsafePointer(to: address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { operation($0, length) }
        }
    }
}

private func openSocket() throws -> Int32 {
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw SocketTransportError.systemCall("socket", errno) }
    do {
        try configureSocket(descriptor)
        return descriptor
    } catch {
        close(descriptor)
        throw error
    }
}

func configureSocket(_ descriptor: Int32) throws {
    guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) >= 0 else {
        throw SocketTransportError.systemCall("fcntl", errno)
    }
    let flags = fcntl(descriptor, F_GETFL)
    guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
        throw SocketTransportError.systemCall("fcntl", errno)
    }
    var noSignal: Int32 = 1
    guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
        throw SocketTransportError.systemCall("setsockopt", errno)
    }
}

private func connectSocket(_ descriptor: Int32, address: UnixSocketAddress, deadline: SocketDeadline) throws {
    if address.withPointer({ connect(descriptor, $0, $1) }) == 0 { return }
    let code = errno
    guard code == EINPROGRESS || code == EINTR else { throw SocketTransportError.systemCall("connect", code) }
    try deadline.wait(for: POLLOUT, on: descriptor)
    var status: Int32 = 0
    var size = socklen_t(MemoryLayout<Int32>.size)
    guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &status, &size) == 0 else {
        throw SocketTransportError.systemCall("getsockopt", errno)
    }
    guard status == 0 else { throw SocketTransportError.systemCall("connect", status) }
}

func connectVerifiedSocket(_ url: URL, deadline: SocketDeadline) throws -> Int32 {
    let address = try UnixSocketAddress(url)
    try PrivateFiles.verifyDirectory(url.deletingLastPathComponent())
    var attributes = stat()
    guard lstat(address.path, &attributes) == 0 else {
        throw SocketTransportError.systemCall("lstat", errno)
    }
    try PrivateFiles.verify(attributes, path: address.path, type: S_IFSOCK)
    let descriptor = try openSocket()
    do {
        try connectSocket(descriptor, address: address, deadline: deadline)
        try verifyPeer(descriptor)
        return descriptor
    } catch {
        close(descriptor)
        throw error
    }
}

func verifyPeer(_ descriptor: Int32) throws {
    var uid: uid_t = 0
    var gid: gid_t = 0
    guard getpeereid(descriptor, &uid, &gid) == 0 else {
        throw SocketTransportError.systemCall("getpeereid", errno)
    }
    guard uid == geteuid() else { throw SocketTransportError.unauthorizedPeer }
}

struct SocketDeadline {
    let end: UInt64

    init(timeout: TimeInterval) throws {
        guard timeout.isFinite, timeout > 0, timeout <= 120 else {
            throw SocketTransportError.invalidConfiguration
        }
        self.end = DispatchTime.now().uptimeNanoseconds + UInt64((timeout * 1_000_000_000).rounded(.up))
    }

    func wait(for events: Int32, on descriptor: Int32) throws {
        var item = pollfd(fd: descriptor, events: Int16(events), revents: 0)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < end else { throw SocketTransportError.timedOut }
            let milliseconds = Int32(1 + (end - now - 1) / 1_000_000)
            let status = poll(&item, 1, milliseconds)
            if status > 0 { return }
            if status == 0 { throw SocketTransportError.timedOut }
            let code = errno
            if code != EINTR { throw SocketTransportError.systemCall("poll", code) }
        }
    }
}

func checkSize(_ size: Int, maximum: Int) throws {
    guard (1 ... maximum).contains(size) else { throw SocketTransportError.invalidFrameSize(size) }
}

func readFrame(from descriptor: Int32, maximum: Int, deadline: SocketDeadline) throws -> Data {
    let header = try readBytes(4, from: descriptor, deadline: deadline)
    let size = header.reduce(0) { ($0 << 8) | Int($1) }
    try checkSize(size, maximum: maximum)
    return try readBytes(size, from: descriptor, deadline: deadline)
}

private func readBytes(_ count: Int, from descriptor: Int32, deadline: SocketDeadline) throws -> Data {
    var result = Data(count: count)
    try result.withUnsafeMutableBytes { bytes in
        var completed = 0
        while completed < count {
            try deadline.wait(for: POLLIN, on: descriptor)
            let size = recv(descriptor, bytes.baseAddress! + completed, count - completed, 0)
            if size > 0 {
                completed += size
                continue
            }
            if size == 0 { throw SocketTransportError.disconnected }
            let code = errno
            if code != EINTR, code != EAGAIN, code != EWOULDBLOCK {
                throw SocketTransportError.systemCall("recv", code)
            }
        }
    }
    return result
}

func writeFrame(_ payload: Data, to descriptor: Int32, deadline: SocketDeadline) throws {
    var header = UInt32(payload.count).bigEndian
    try withUnsafeBytes(of: &header) { try writeBytes($0, to: descriptor, deadline: deadline) }
    try payload.withUnsafeBytes { try writeBytes($0, to: descriptor, deadline: deadline) }
}

private func writeBytes(
    _ bytes: UnsafeRawBufferPointer,
    to descriptor: Int32,
    deadline: SocketDeadline
) throws {
    var completed = 0
    while completed < bytes.count {
        try deadline.wait(for: POLLOUT, on: descriptor)
        let size = send(descriptor, bytes.baseAddress! + completed, bytes.count - completed, 0)
        if size > 0 {
            completed += size
            continue
        }
        if size == 0 { throw SocketTransportError.disconnected }
        let code = errno
        if code != EINTR, code != EAGAIN, code != EWOULDBLOCK {
            throw SocketTransportError.systemCall("send", code)
        }
    }
}
