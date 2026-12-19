import CRemovefile
import Darwin
import Foundation
import OSLog
import StagefrightCore

struct PrivateCommandHome {
    private typealias DirectoryStream = UnsafeMutablePointer<DIR>
    private static let logger = Logger(subsystem: "com.nielsmadan.stagefright", category: "execution")
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    let path: String
    private let device: dev_t
    private let inode: ino_t

    init(parent: URL? = nil, prefix: String = "stagefright-home") throws {
        let directory: URL
        if let parent {
            try StagefrightPaths(directory: parent).prepare()
            directory = parent
        } else {
            let length = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
            guard length > 0 else { throw CredentialBrokerError.launch(errno) }
            var buffer = [CChar](repeating: 0, count: length)
            let temporaryDirectory = try buffer.withUnsafeMutableBufferPointer {
                let count = confstr(_CS_DARWIN_USER_TEMP_DIR, $0.baseAddress, $0.count)
                guard count > 0, count <= $0.count, let path = String(validatingCString: $0.baseAddress!),
                      path.hasPrefix("/") else { throw CredentialBrokerError.launch(EINVAL) }
                return path
            }
            directory = URL(fileURLWithPath: temporaryDirectory, isDirectory: true)
        }
        let template = directory.appendingPathComponent(prefix + ".XXXXXX").path
        var name = Array(template.utf8CString)
        let path = try name.withUnsafeMutableBufferPointer {
            guard let created = mkdtemp($0.baseAddress) else { throw CredentialBrokerError.launch(errno) }
            return String(cString: created)
        }
        var metadata = stat()
        do {
            guard lstat(path, &metadata) == 0 else { throw CredentialBrokerError.launch(errno) }
            try StagefrightPaths(directory: URL(fileURLWithPath: path, isDirectory: true)).prepare()
        } catch {
            rmdir(path)
            throw error
        }
        self.path = path
        self.device = metadata.st_dev
        self.inode = metadata.st_ino
    }

    func remove() {
        var code = removeIfCurrent()
        if code == EACCES || code == EPERM {
            restoreOwnerAccess()
            code = removeIfCurrent()
        }
        if code != 0 {
            Self.logger.error("Could not remove a temporary command home (errno \(code, privacy: .public)).")
        }
    }

    private func removeIfCurrent() -> Int32 {
        var metadata = stat()
        guard lstat(path, &metadata) == 0 else {
            let code = errno
            return code == ENOENT ? 0 : code
        }
        guard isOwnedDirectory(metadata), metadata.st_ino == inode else { return ESTALE }
        return removefile(path, nil, UInt32(REMOVEFILE_RECURSIVE)) == 0 ? 0 : errno
    }

    private func restoreOwnerAccess() {
        guard let root = writableDirectory(open(path, Self.directoryFlags), expectedInode: inode) else { return }
        var directories = [root]
        while let parent = directories.last {
            guard let entry = readdir(parent) else {
                closedir(directories.removeLast())
                continue
            }
            let type = Int32(entry.pointee.d_type)
            guard type == DT_DIR || type == DT_UNKNOWN else { continue }
            let child = withUnsafeBytes(of: entry.pointee.d_name) { raw -> DirectoryStream? in
                let name = raw.bindMemory(to: CChar.self).baseAddress!
                guard strcmp(name, ".") != 0, strcmp(name, "..") != 0 else { return nil }
                return writableDirectory(openat(dirfd(parent), name, Self.directoryFlags))
            }
            if let child { directories.append(child) }
        }
    }

    private func writableDirectory(_ descriptor: Int32, expectedInode: ino_t? = nil) -> DirectoryStream? {
        guard descriptor >= 0 else { return nil }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, isOwnedDirectory(metadata),
              expectedInode == nil || metadata.st_ino == expectedInode else {
            close(descriptor)
            return nil
        }
        let mode = metadata.st_mode & 0o7777
        guard mode & 0o700 == 0o700 || fchmod(descriptor, mode | 0o700) == 0,
              let directory = fdopendir(descriptor) else {
            close(descriptor)
            return nil
        }
        return directory
    }

    private func isOwnedDirectory(_ metadata: stat) -> Bool {
        metadata.st_mode & S_IFMT == S_IFDIR && metadata.st_dev == device && metadata.st_uid == geteuid()
    }
}
