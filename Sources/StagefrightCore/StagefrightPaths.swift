import Darwin
import Foundation

public struct StagefrightPaths: Equatable, Sendable {
    public let directory: URL

    public var database: URL { directory.appendingPathComponent("requests.sqlite3") }
    public var socket: URL { directory.appendingPathComponent("control.sock") }

    public init(directory: URL) {
        self.directory = directory
    }

    public static var currentUser: Self {
        Self(directory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Stagefright", isDirectory: true))
    }

    public static func configured(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Self {
        guard let path = environment["STAGEFRIGHT_STATE_DIR"] else { return .currentUser }
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw StagefrightPathError.invalidStateDirectory
        }
        return Self(directory: URL(fileURLWithPath: path, isDirectory: true))
    }

    public func prepare() throws {
        try PrivateFiles.prepareDirectory(directory)
    }
}

public enum StagefrightPathError: Error, Equatable, LocalizedError, Sendable {
    case invalidFileURL
    case invalidStateDirectory
    case insecurePath(String)
    case systemCall(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidFileURL:
            "Stagefright needs an absolute local file URL."
        case .invalidStateDirectory:
            "STAGEFRIGHT_STATE_DIR must be an absolute path."
        case .insecurePath(let path):
            "Stagefright cannot use a path that is shared, has the wrong owner or has the wrong type. \(path)"
        case .systemCall(let operation, let code):
            "\(operation) failed. \(String(cString: strerror(code)))"
        }
    }
}

enum PrivateFiles {
    static func checkedPath(_ url: URL) throws -> String {
        guard url.isFileURL, url.host?.isEmpty != false, url.path.hasPrefix("/"), !url.path.utf8.contains(0) else {
            throw StagefrightPathError.invalidFileURL
        }
        return url.path
    }

    static func prepareDirectory(_ url: URL) throws {
        let path = try checkedPath(url)
        if mkdir(path, 0o700) != 0 && errno != EEXIST {
            throw StagefrightPathError.systemCall("mkdir", errno)
        }
        try verifyDirectory(url)
    }

    static func verifyDirectory(_ url: URL) throws {
        let path = try checkedPath(url)
        var attributes = stat()
        guard lstat(path, &attributes) == 0 else {
            throw StagefrightPathError.systemCall("lstat", errno)
        }
        try verify(attributes, path: path, type: S_IFDIR)
    }

    static func openFile(_ url: URL) throws -> Int32 {
        let path = try checkedPath(url)
        let descriptor = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw StagefrightPathError.systemCall("open", errno) }
        do {
            try verifyFile(descriptor, path: path)
            return descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    static func verifyFile(_ descriptor: Int32, path: String) throws {
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0 else {
            throw StagefrightPathError.systemCall("fstat", errno)
        }
        try verifyMode(attributes, path: path, type: S_IFREG)
        try verifyACL(acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED), path: path, operation: "acl_get_fd_np")
    }

    static func verifyFileIfPresent(_ path: String) throws -> Bool {
        var attributes = stat()
        guard lstat(path, &attributes) == 0 else {
            let code = errno
            if code == ENOENT { return false }
            throw StagefrightPathError.systemCall("lstat", code)
        }
        try verify(attributes, path: path, type: S_IFREG)
        return true
    }

    static func verify(_ attributes: stat, path: String, type: mode_t) throws {
        try verifyMode(attributes, path: path, type: type)
        try verifyACL(acl_get_link_np(path, ACL_TYPE_EXTENDED), path: path, operation: "acl_get_link_np")
    }

    private static func verifyMode(_ attributes: stat, path: String, type: mode_t) throws {
        let mode = attributes.st_mode
        guard mode & S_IFMT == type, mode & 0o077 == 0, attributes.st_uid == geteuid() else {
            throw StagefrightPathError.insecurePath(path)
        }
    }

    private static func verifyACL(_ acl: acl_t?, path: String, operation: String) throws {
        guard let acl else {
            let code = errno
            if code == ENOENT { return }
            throw StagefrightPathError.systemCall(operation, code)
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var id = ACL_FIRST_ENTRY
        var entry: acl_entry_t?
        while acl_get_entry(acl, Int32(id.rawValue), &entry) == 0 {
            var tag = ACL_UNDEFINED_TAG
            guard acl_get_tag_type(entry, &tag) == 0 else {
                throw StagefrightPathError.systemCall("acl_get_tag_type", errno)
            }
            guard tag == ACL_EXTENDED_DENY else { throw StagefrightPathError.insecurePath(path) }
            id = ACL_NEXT_ENTRY
        }
        let code = errno
        guard code == EINVAL else { throw StagefrightPathError.systemCall("acl_get_entry", code) }
    }
}
