import Darwin
import Foundation

public enum SessionKeyFile {
    public static func read(path: String) throws -> String {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw StagefrightPathError.invalidFileURL }
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw StagefrightPathError.systemCall("open session key", errno) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try PrivateFiles.verifyFile(fd, path: path)
        var data = try handle.read(upToCount: 66) ?? Data()
        if data.last == 10 { data.removeLast() }
        guard let key = String(data: data, encoding: .utf8), RequestReceipt.isValid(key) else {
            throw RequestStoreError.invalidRequest("The session key file must contain one 64-character lowercase hex key.")
        }
        return key
    }
}
