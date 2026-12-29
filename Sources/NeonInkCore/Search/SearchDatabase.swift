import Darwin
import Foundation
import SQLite3

public struct SearchDatabaseError: Error, Equatable, LocalizedError, Sendable {
    public let code: Int32
    public let message: String

    public init(code: Int32, message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? {
        "SQLite error (\(code)): \(message)"
    }

    public var isCorruption: Bool {
        let primaryCode = code & 0xFF
        return primaryCode == SQLITE_CORRUPT
            || primaryCode == SQLITE_NOTADB
            || primaryCode == SQLITE_FORMAT
    }

    static let recoveryRequired = SearchDatabaseError(
        code: SQLITE_CORRUPT,
        message: "Search index was reset after corruption and requires rebuild."
    )
}

enum SQLiteBinding {
    case text(String)
    case int64(Int64)
    case null

    static func seconds(_ date: Date?) -> Int64? {
        date.flatMap { Int64(exactly: floor($0.timeIntervalSince1970)) }
    }

    static func timestamp(_ date: Date?) -> Self {
        seconds(date).map(int64) ?? .null
    }
}

typealias SearchDatabase = SQLiteConnection

/// Each connection has one owner. Statements never escape a synchronous operation.
final class SQLiteConnection {
    private let handle: OpaquePointer
    var onStatementForTesting: (@Sendable (String) -> Void)?

    /// SQLite counts writes on this connection separately from commits made
    /// through another handle (for example, a second workspace window).
    struct Version: Equatable {
        let local: Int64
        let external: Int64
    }

    func version() throws -> Version {
        var external: Int64 = 0
        try run("PRAGMA data_version") { external = Self.int64($0, 0) }
        return Version(local: sqlite3_total_changes64(handle), external: external)
    }

    init(url: URL, readOnly: Bool = false) throws {
        let parentDirectory = url.deletingLastPathComponent()
        if !readOnly, !parentDirectory.path.isEmpty {
            try FileManager.default.createDirectory(
                at: parentDirectory,
                withIntermediateDirectories: true
            )
        }

        var connection: OpaquePointer?
        let access = readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        let flags = access | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW
        // Foundation strips /private from /private/var. SQLite's NOFOLLOW rejects
        // aliases in any path component, so resolve only the parent with realpath.
        guard let parent = Darwin.realpath(parentDirectory.path, nil) else {
            throw SearchDatabaseError(code: SQLITE_CANTOPEN, message: "Cannot resolve the database directory.")
        }
        defer { free(parent) }
        let path = (String(cString: parent) as NSString).appendingPathComponent(url.lastPathComponent)
        let code = sqlite3_open_v2(path, &connection, flags, nil)
        guard code == SQLITE_OK, let connection else {
            let message: String
            if let connection, let cMessage = sqlite3_errmsg(connection) {
                message = String(cString: cMessage)
            } else if let cErr = sqlite3_errstr(code) {
                message = String(cString: cErr)
            } else {
                message = "Unable to open SQLite database."
            }
            if let connection {
                sqlite3_close_v2(connection)
            }
            throw SearchDatabaseError(code: code, message: message)
        }
        handle = connection
        sqlite3_busy_timeout(handle, 5000)
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    func transaction<Result>(_ operation: () throws -> Result) throws -> Result {
        try run("BEGIN IMMEDIATE")
        do {
            let result = try operation()
            try run("COMMIT")
            return result
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    func run(_ sql: String, _ bindings: [String] = [], row: ((OpaquePointer) throws -> Void)? = nil) throws {
        try run(sql, bindings: bindings.map(SQLiteBinding.text), row: row)
    }

    /// Unbounded reads can spend a long time in a single step, even with no
    /// matches. The owning index actor runs one synchronous statement at a time.
    func readCancellable(_ sql: String, bindings: [SQLiteBinding], row: @escaping (OpaquePointer) -> Void) throws {
        try Task.checkCancellation()
        sqlite3_progress_handler(handle, 1000, { _ in Task.isCancelled ? 1 : 0 }, nil)
        defer { sqlite3_progress_handler(handle, 0, nil, nil) }
        do {
            try run(sql, bindings: bindings) { statement in
                try Task.checkCancellation()
                row(statement)
            }
        } catch let error as SearchDatabaseError where error.code == SQLITE_INTERRUPT && Task.isCancelled {
            throw CancellationError()
        }
        try Task.checkCancellation()
    }

    func run(_ sql: String, bindings: [SQLiteBinding], row: ((OpaquePointer) throws -> Void)? = nil) throws {
        try prepared(sql) { statement in
            try execute(statement, bindings: bindings, row: row)
        }
    }

    /// Prepare once for a whole scan. The caller owns the transaction.
    func runBatch<Rows: Sequence>(_ sql: String, rows: Rows, bindings: (Rows.Element) throws -> [SQLiteBinding]) throws {
        try prepared(sql) { statement in
            for item in rows {
                try Task.checkCancellation()
                try execute(statement, bindings: bindings(item), row: nil)
                guard sqlite3_reset(statement) == SQLITE_OK else { throw failure() }
            }
        }
    }

    private func prepared(_ sql: String, operation: (OpaquePointer) throws -> Void) throws {
        onStatementForTesting?(sql)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw failure()
        }
        defer { sqlite3_finalize(statement) }

        try operation(statement)
    }

    private func execute(_ statement: OpaquePointer, bindings: [SQLiteBinding], row: ((OpaquePointer) throws -> Void)?) throws {
        guard sqlite3_bind_parameter_count(statement) == bindings.count else {
            throw SearchDatabaseError(code: SQLITE_RANGE, message: "Unexpected number of SQLite parameters.")
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, binding) in bindings.enumerated() {
            let index = Int32(offset + 1)
            let code: Int32
            switch binding {
            case .text(let value):
                code = value.withCString { pointer in
                    sqlite3_bind_text64(
                        statement,
                        index,
                        pointer,
                        UInt64(value.utf8.count),
                        transient,
                        UInt8(SQLITE_UTF8)
                    )
                }
            case .null:
                code = sqlite3_bind_null(statement, index)
            case .int64(let value):
                code = sqlite3_bind_int64(statement, index, value)
            }
            guard code == SQLITE_OK else {
                throw failure()
            }
        }

        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                try row?(statement)
            case SQLITE_DONE:
                return
            default:
                throw failure()
            }
        }
    }

    var lastID: Int64 {
        sqlite3_last_insert_rowid(handle)
    }

    static func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        guard let pointer = sqlite3_column_text(statement, column) else {
            return ""
        }
        let count = Int(sqlite3_column_bytes(statement, column))
        guard count > 0 else { return "" }
        return String(decoding: UnsafeBufferPointer(start: pointer, count: count), as: UTF8.self)
    }

    static func int64(_ statement: OpaquePointer, _ column: Int32) -> Int64 {
        sqlite3_column_int64(statement, column)
    }

    /// A stable sibling covers marker publication, opening the corresponding
    /// file and conditional completion. Give a background opener time for a
    /// durable marker flush or initial schema commit, with short cancellable waits.
    private static func lockRecovery(in directory: Int32, marker: URL, waitForRetry: (UInt32) throws -> Void) throws -> Int32 {
        var remaining: UInt32 = Thread.isMainThread ? 25_000 : 250_000
        let deadline = ContinuousClock.now + .microseconds(Int(remaining))
        var delay: UInt32 = 1000
        var fd: Int32
        repeat {
            try Task.checkCancellation()
            fd = Darwin.openat(directory, marker.lastPathComponent + ".lock",
                               O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, mode_t(0o600))
            if fd >= 0 { break }
            let code = errno
            guard code == EAGAIN || code == EINTR, remaining > 0, ContinuousClock.now < deadline else {
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            let wait = min(delay, remaining)
            try waitForRetry(wait)
            remaining -= wait
            delay = min(delay * 2, 8000)
        } while true
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            Darwin.close(fd)
            throw POSIXError(.EINVAL)
        }
        return fd
    }

    static func withRecoveryLock<T>(at url: URL, waitForRetry: (UInt32) throws -> Void = { _ = Darwin.usleep($0) },
                                    _ operation: (Int32, URL) throws -> T) throws -> T {
        guard let directory = try AppStateFileStorage.openBaseDirectory(
            at: url.deletingLastPathComponent(), createIfMissing: true
        ) else { throw SearchDatabaseError.recoveryRequired }
        defer { Darwin.close(directory) }
        let marker = url.appendingPathExtension("rebuilding")
        let lock = try lockRecovery(in: directory, marker: marker, waitForRetry: waitForRetry)
        defer { Darwin.close(lock) }
        return try operation(directory, marker)
    }

    /// Persist the recovery requirement before unlinking SQLite. Never
    /// supersede another recovery on behalf of a stale connection.
    static func discardCorruptDatabase(at url: URL, expecting original: FilesystemIdentity?) throws {
        try withRecoveryLock(at: url) { directory, marker in
            guard original == LibraryFileSystem.fileIdentity(of: url) else { throw POSIXError(.ESTALE) }
            let previous = try recoveryID(in: directory, marker: marker)
            try AppStateFileStorage.writeAtomically(
                data: Data(UUID().uuidString.utf8),
                inDirectoryFD: directory,
                targetName: marker.lastPathComponent,
                targetPath: marker.path,
                noClobber: previous == nil,
                operation: "mark search index for rebuild"
            )
            guard original == LibraryFileSystem.fileIdentity(of: url) else { throw POSIXError(.ESTALE) }
            try removeDatabaseFiles(at: url)
        }
    }

    static func completeRecovery(at url: URL, expecting identity: FilesystemIdentity, id: UUID) throws {
        try withRecoveryLock(at: url) { directory, marker in
            guard LibraryFileSystem.fileIdentity(of: url) == identity else { throw POSIXError(.ESTALE) }
            guard let currentID = try recoveryID(in: directory, marker: marker) else { return }
            guard id == currentID else { throw POSIXError(.ESTALE) }
            if Darwin.unlinkat(directory, marker.lastPathComponent, 0) != 0, errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    static func recoveryID(in directory: Int32, marker: URL) throws -> UUID? {
        guard let file = try AppStateFileStorage.readBoundedRegularFile(
            inDirectoryFD: directory, name: marker.lastPathComponent, fullPath: marker.path, maxBytes: 36
        ) else { return nil }
        guard let id = UUID(uuidString: String(decoding: file.data, as: UTF8.self)) else {
            throw SearchDatabaseError.recoveryRequired
        }
        return id
    }

    static func removeDatabaseFiles(at url: URL) throws {
        let basePath = url.path(percentEncoded: false)
        let candidates = [
            basePath,
            basePath + "-wal",
            basePath + "-shm",
            basePath + "-journal"
        ]
        for path in candidates {
            let file = URL(fileURLWithPath: path)
            guard LibraryFileSystem.fileIdentity(of: file) != nil else { continue }
            // unlink never recurses into a directory if the entry changes during cleanup.
            if Darwin.unlink(path) != 0, errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    private func failure() -> SearchDatabaseError {
        let code = sqlite3_errcode(handle)
        let message = sqlite3_errmsg(handle).map { String(cString: $0) }
            ?? sqlite3_errstr(code).map { String(cString: $0) }
            ?? "SQLite operation failed."
        return SearchDatabaseError(code: code, message: message)
    }
}
