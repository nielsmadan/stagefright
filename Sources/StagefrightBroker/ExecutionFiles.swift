import CryptoKit
import Darwin
import Foundation
import StagefrightCore

final class OwnedDescriptor {
    private(set) var fd: Int32

    init(_ fd: Int32) {
        self.fd = fd
    }

    deinit { close() }

    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    func configureForSpawn() throws {
        if fd <= STDERR_FILENO {
            let duplicate = fcntl(fd, F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
            guard duplicate >= 0 else { throw CredentialBrokerError.launch(errno) }
            close()
            fd = duplicate
        } else {
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw CredentialBrokerError.launch(errno) }
        }
    }
}

struct CheckedDirectory {
    let path: String
    let descriptor: OwnedDescriptor
    let identity: WorkingDirectoryIdentity
    let effectivePath: String

    init(_ path: String) throws {
        guard isAbsolutePath(path) else { throw CredentialBrokerError.directoryChanged }
        let fd = open(path, O_SEARCH | O_CLOEXEC)
        guard fd >= 0 else { throw CredentialBrokerError.directoryChanged }
        let descriptor = OwnedDescriptor(fd)
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR else {
            throw CredentialBrokerError.directoryChanged
        }
        try descriptor.configureForSpawn()
        self.path = path
        self.descriptor = descriptor
        self.identity = Self.identity(metadata)
        self.effectivePath = try Self.path(of: descriptor)
        try verifyPath()
    }

    func verifyPath() throws {
        var metadata = stat()
        guard stat(path, &metadata) == 0, Self.identity(metadata) == identity,
              try Self.path(of: descriptor).utf8.elementsEqual(effectivePath.utf8) else {
            throw CredentialBrokerError.directoryChanged
        }
    }

    private static func path(of descriptor: OwnedDescriptor) throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor.fd, F_GETPATH, &buffer) == 0,
              let path = buffer.withUnsafeBufferPointer({ String(validatingCString: $0.baseAddress!) }),
              isAbsolutePath(path) else {
            throw CredentialBrokerError.directoryChanged
        }
        return path
    }

    private static func identity(_ metadata: stat) -> WorkingDirectoryIdentity {
        WorkingDirectoryIdentity(device: UInt64(UInt32(bitPattern: metadata.st_dev)), inode: metadata.st_ino)
    }
}

struct CheckedExecutable {
    let path: String
    let sha256: String
    private let descriptor: OwnedDescriptor
    private let fingerprint: Fingerprint

    init(_ path: String) throws {
        guard isAbsolutePath(path), access(path, X_OK) == 0 else {
            throw CredentialBrokerError.invalidExecutable
        }
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CredentialBrokerError.invalidExecutable }
        let descriptor = OwnedDescriptor(fd)
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size >= 0 else {
            throw CredentialBrokerError.invalidExecutable
        }

        let initial = Fingerprint(metadata)
        let digest = try Self.hash(fd: fd, size: metadata.st_size)
        guard fstat(fd, &metadata) == 0, Fingerprint(metadata) == initial else {
            throw CredentialBrokerError.executableChanged
        }
        self.path = path
        self.descriptor = descriptor
        self.sha256 = digest
        self.fingerprint = initial
        try verifyPath()
    }

    var pinned: PinnedExecutable { PinnedExecutable(path: path, sha256: sha256) }
    var byteCount: off_t { fingerprint.size }
    var launchFingerprint: String { fingerprint.launchValue }

    func verifyPath() throws {
        var metadata = stat()
        guard fstat(descriptor.fd, &metadata) == 0, Fingerprint(metadata) == fingerprint,
              stat(path, &metadata) == 0, Fingerprint(metadata) == fingerprint else {
            throw CredentialBrokerError.executableChanged
        }
    }

    private static func hash(fd: Int32, size: off_t) throws -> String {
        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var remaining = size
        while remaining > 0 {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, min($0.count, Int(remaining))) }
            if count == -1, errno == EINTR { continue }
            guard count > 0 else { throw CredentialBrokerError.executableChanged }
            buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<count])) }
            remaining -= off_t(count)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private struct Fingerprint: Equatable {
        let device: dev_t
        let inode: ino_t
        let mode: mode_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        var launchValue: String {
            "\(device):\(inode):\(mode):\(size):\(modifiedSeconds):\(modifiedNanoseconds):\(changedSeconds):\(changedNanoseconds)"
        }

        init(_ value: stat) {
            self.device = value.st_dev
            self.inode = value.st_ino
            self.mode = value.st_mode
            self.size = value.st_size
            self.modifiedSeconds = value.st_mtimespec.tv_sec
            self.modifiedNanoseconds = value.st_mtimespec.tv_nsec
            self.changedSeconds = value.st_ctimespec.tv_sec
            self.changedNanoseconds = value.st_ctimespec.tv_nsec
        }
    }
}

private func isAbsolutePath(_ value: String) -> Bool {
    value.utf8.first == 47 && value.utf8.count <= StagefrightLimits.directoryBytes && !value.utf8.contains(0)
}
