import CSQLite
import Darwin
import Foundation

enum SQLiteValue {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)
}

struct SQLiteRow {
    let statement: OpaquePointer

    func integer(_ index: Int32) -> Int { Int(sqlite3_column_int64(statement, index)) }
    func real(_ index: Int32) -> Double { sqlite3_column_double(statement, index) }

    func text(_ index: Int32) -> String? {
        guard let bytes = sqlite3_column_text(statement, index) else { return nil }
        let count = Int(sqlite3_column_bytes(statement, index))
        return String(bytes: UnsafeBufferPointer(start: bytes, count: count), encoding: .utf8)
    }

    func blob(_ index: Int32) -> Data? {
        guard let bytes = sqlite3_column_blob(statement, index) else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, index)))
    }
}

final class SQLiteDatabase {
    private let connection: OpaquePointer

    static func open(url: URL, migrate: (SQLiteDatabase) throws -> Void) throws -> SQLiteDatabase {
        _ = try PrivateFiles.checkedPath(url)
        let directory = url.deletingLastPathComponent()
        try PrivateFiles.prepareDirectory(directory)
        // SQLite's NOFOLLOW rejects symlinked ancestors such as macOS /tmp.
        guard let resolved = realpath(directory.path, nil) else {
            throw StagefrightPathError.systemCall("realpath", errno)
        }
        defer { free(resolved) }
        let databaseURL = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            .appendingPathComponent(url.lastPathComponent)
        let lock = try PrivateFiles.openFile(databaseURL.appendingPathExtension("bootstrap.lock"))
        defer { close(lock) }
        while flock(lock, LOCK_EX) != 0 {
            let code = errno
            guard code == EINTR else { throw StagefrightPathError.systemCall("flock", code) }
        }
        try ensureFile(databaseURL)
        for suffix in ["-wal", "-shm", "-journal"] {
            _ = try PrivateFiles.verifyFileIfPresent(databaseURL.path + suffix)
        }
        let database = try SQLiteDatabase(path: databaseURL.path)
        try migrate(database)
        return database
    }

    private static func ensureFile(_ url: URL) throws {
        let path = try PrivateFiles.checkedPath(url)
        // Closing another descriptor to the database can release SQLite's POSIX locks.
        if try PrivateFiles.verifyFileIfPresent(path) { return }
        let descriptor = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw StagefrightPathError.systemCall("open", errno) }
        defer { close(descriptor) }
        try PrivateFiles.verifyFile(descriptor, path: path)
    }

    private init(path: String) throws {
        var connection: OpaquePointer?
        let status = sqlite3_open_v2(path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
        guard status == SQLITE_OK, let connection else {
            let failure = Self.failure(connection, code: status)
            sqlite3_close_v2(connection)
            throw failure
        }
        self.connection = connection
        try check(sqlite3_busy_timeout(connection, 5_000))
        try execute("PRAGMA foreign_keys=ON; PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA fullfsync=ON;")
    }

    deinit { sqlite3_close_v2(connection) }

    func execute(_ sql: String) throws {
        try check(sqlite3_exec(connection, sql, nil, nil, nil))
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    @discardableResult
    func write(_ sql: String, _ values: [SQLiteValue] = []) throws -> Int {
        try withStatement(sql, values) { statement in
            let status = sqlite3_step(statement)
            guard status == SQLITE_DONE else { throw Self.failure(connection, code: status) }
            return Int(sqlite3_changes(connection))
        }
    }

    func read<T>(
        _ sql: String,
        _ values: [SQLiteValue] = [],
        _ map: (SQLiteRow) throws -> T
    ) throws -> [T] {
        try withStatement(sql, values) { statement in
            var rows: [T] = []
            while true {
                let status = sqlite3_step(statement)
                switch status {
                case SQLITE_ROW: rows.append(try map(SQLiteRow(statement: statement)))
                case SQLITE_DONE: return rows
                default: throw Self.failure(connection, code: status)
                }
            }
        }
    }

    func firstMatch<T>(_ sql: String, _ values: [SQLiteValue], while shouldContinue: () -> Bool,
                       _ match: (SQLiteRow) throws -> T?) throws -> T? {
        try withStatement(sql, values) { statement in
            while shouldContinue() {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    if let result = try match(SQLiteRow(statement: statement)) { return result }
                case SQLITE_DONE: return nil
                case let code: throw Self.failure(connection, code: code)
                }
            }
            return nil
        }
    }

    private func withStatement<T>(
        _ sql: String,
        _ values: [SQLiteValue],
        _ body: (OpaquePointer) throws -> T
    ) throws -> T {
        var prepared: OpaquePointer?
        try check(sqlite3_prepare_v2(connection, sql, -1, &prepared, nil))
        guard let prepared else { throw RequestStoreError.corruptStorage }
        defer { sqlite3_finalize(prepared) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            let status: Int32
            switch value {
            case .null:
                status = sqlite3_bind_null(prepared, position)
            case .integer(let value):
                status = sqlite3_bind_int64(prepared, position, value)
            case .real(let value):
                status = sqlite3_bind_double(prepared, position, value)
            case .text(let value):
                status = value.withCString {
                    sqlite3_bind_text(prepared, position, $0, Int32(value.utf8.count), transient)
                }
            case .blob(let value):
                status = value.withUnsafeBytes {
                    sqlite3_bind_blob(prepared, position, $0.baseAddress, Int32($0.count), transient)
                }
            }
            try check(status)
        }
        return try body(prepared)
    }

    private func check(_ code: Int32) throws {
        guard code == SQLITE_OK else { throw Self.failure(connection, code: code) }
    }

    private static func failure(_ connection: OpaquePointer?, code: Int32) -> RequestStoreError {
        let message = connection.map { String(cString: sqlite3_errmsg($0)) } ?? String(cString: sqlite3_errstr(code))
        return .storage(code: code, message: message)
    }
}
