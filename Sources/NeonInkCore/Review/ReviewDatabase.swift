import Darwin
import Foundation
import SQLite3

/// A private, non-disposable database. Only the Inbox actor owns the connection.
/// Statements are reset before leaving each synchronous call, including on errors.
final class ReviewDatabase {
    static let schemaVersion = 1
    private let handle: OpaquePointer
    private var statements: [String: OpaquePointer] = [:]
    let url: URL
    private let identity: FilesystemIdentity?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private(set) var fullScanSteps = 0
    private(set) var sorts = 0

    func resetWorkCounts() {
        fullScanSteps = 0
        sorts = 0
    }

    private static func openFolder(at directory: URL, create: Bool) throws -> Int32? {
        do {
            return try AppStateFileStorage.openBaseDirectory(at: directory, createIfMissing: create)
        } catch {
            throw ReviewStoreError.fileAccess(error, operation: "open review folder", url: directory)
        }
    }

    /// Even an empty retained folder is evidence of a prior Inbox. Never let
    /// SQLite recover a journal into a fresh database or sweep saved versions.
    private static func checkMissingDatabase(at url: URL, in base: Int32) throws {
        let name = url.lastPathComponent
        let retained = ReviewSnapshotFiles(directory: url.deletingLastPathComponent()).snapshots.lastPathComponent
        for sibling in [retained, name + "-journal", name + "-shm", name + "-wal"] {
            var info = stat()
            if Darwin.fstatat(base, sibling, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                throw ReviewStoreError.corruptedStateFile(path: url.path, underlyingDescription: "Missing Inbox database.")
            }
            guard errno == ENOENT else { throw io(url, "inspect Inbox files") }
        }
    }

    static func open(at url: URL, create: Bool) throws -> ReviewDatabase? {
        let directory = url.deletingLastPathComponent()
        guard let base = try openFolder(at: directory, create: create) else { return nil }
        defer { Darwin.close(base) }
        let name = url.lastPathComponent
        var info = stat()
        if Darwin.fstatat(base, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw io(url, "inspect database") }
            try checkMissingDatabase(at: url, in: base)
            guard create else { return nil }
            try createEmptyDatabase(at: url, in: base)
            guard Darwin.fstatat(base, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw io(url, "inspect database") }
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw ReviewStoreError.corruptedStateFile(path: url.path, underlyingDescription: "Expected a private database file.")
        }
        // Foundation folds /private/var into /var. Resolve the directory alias only,
        // then require SQLite to reject symlinks at the database path.
        guard let real = Darwin.realpath(directory.path, nil) else { throw io(url, "locate database") }
        defer { free(real) }
        let path = (String(cString: real) as NSString).appendingPathComponent(name)
        var connection: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW
        let result = sqlite3_open_v2(path, &connection, flags, nil)
        guard result == SQLITE_OK, let connection else {
            if let connection { sqlite3_close_v2(connection) }
            throw sqliteError(url, code: result)
        }
        let db = ReviewDatabase(url: url, handle: connection, identity: identity(of: info))
        sqlite3_busy_timeout(connection, 5_000)
        try db.validateFile()
        try db.run("PRAGMA foreign_keys = ON")
        try db.run("PRAGMA trusted_schema = OFF")
        try db.run("PRAGMA synchronous = FULL")
        try db.run("PRAGMA secure_delete = ON")
        try db.validateSchema()
        return db
    }

    func validateSchema() throws {
        let version = try integer("PRAGMA user_version")
        guard version != 0 else { throw corrupt("Missing Inbox schema.") }
        guard version == Self.schemaVersion else {
            throw ReviewStoreError.unsupportedSchemaVersion(found: version, supported: Self.schemaVersion)
        }
        // An incomplete schema must fail before a write can omit accounting or
        // recovery can decide that a saved file is no longer referenced.
        guard try integer("""
        SELECT count(*) FROM sqlite_master
        WHERE (type = 'table' AND name IN ('libraries', 'documents', 'retained', 'retention', 'history', 'pending_renames'))
           OR (type = 'trigger' AND name IN ('retain_source', 'release_source'))
           OR (type = 'index' AND name IN ('oldest_snapshot', 'library_history', 'library_renames'))
        """) == 11 else { throw corrupt("Incomplete Inbox schema.") }
    }

    /// Publish a complete, empty schema without replacing a concurrent opener's file.
    /// An interruption during setup must never leave a zero-length Inbox database.
    /// Only this empty template is serialized. All user data is written with SQL.
    private static func createEmptyDatabase(at url: URL, in directory: Int32) throws {
        var connection: OpaquePointer?
        let result = sqlite3_open_v2(":memory:", &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard result == SQLITE_OK, let connection else {
            if let connection { sqlite3_close_v2(connection) }
            throw sqliteError(url, code: result)
        }
        let template = ReviewDatabase(url: url, handle: connection, identity: nil)
        try template.createSchema()
        var count: Int64 = 0
        guard let memory = sqlite3_serialize(template.handle, "main", &count, 0) else {
            throw sqliteError(url, code: SQLITE_NOMEM)
        }
        defer { sqlite3_free(memory) }
        do {
            try AppStateFileStorage.writeAtomically(
                data: Data(bytes: memory, count: Int(count)), inDirectoryFD: directory,
                targetName: url.lastPathComponent, targetPath: url.path, noClobber: true, operation: "create database"
            )
        } catch AppStateFileStorageError.ioFailure(_, _, EEXIST, _) {
            // Validate the winner's database just like any existing file.
        } catch {
            throw ReviewStoreError.fileAccess(error, operation: "create database", url: url)
        }
    }

    private init(url: URL, handle: OpaquePointer, identity: FilesystemIdentity?) {
        self.url = url
        self.handle = handle
        self.identity = identity
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close_v2(handle)
    }

    private static func identity(of info: stat) -> FilesystemIdentity {
        FilesystemIdentity(systemNumber: UInt64(UInt32(bitPattern: info.st_dev)), fileNumber: info.st_ino)
    }

    func validateFile() throws {
        guard let identity else { return } // In-memory schema template.
        var info = stat()
        let found = Darwin.lstat(url.path, &info) == 0
        if !found, errno == ENOENT, let base = try Self.openFolder(at: url.deletingLastPathComponent(), create: false) {
            defer { Darwin.close(base) }
            try Self.checkMissingDatabase(at: url, in: base)
        }
        guard found, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              Self.identity(of: info) == identity else {
            throw ReviewStoreError.storageIOFailure(operation: "verify database", path: url.path,
                                                    underlyingDescription: "The Inbox database was moved or replaced. Reopen Neon Ink.")
        }
        guard info.st_size >= 100 else { throw corrupt("Incomplete SQLite database header.") }
    }

    private func createSchema() throws {
        try transaction {
            try run("CREATE TABLE libraries (library TEXT PRIMARY KEY, record BLOB NOT NULL) WITHOUT ROWID")
            try run("""
            CREATE TABLE documents (
                library TEXT NOT NULL REFERENCES libraries ON DELETE CASCADE, path TEXT NOT NULL,
                title TEXT NOT NULL, format TEXT NOT NULL, size INTEGER NOT NULL, modified REAL, device INTEGER, inode INTEGER,
                presence TEXT NOT NULL, origin TEXT NOT NULL, revision TEXT NOT NULL, previous TEXT, baseline TEXT, generation INTEGER NOT NULL,
                read_revision TEXT, read_generation INTEGER, read_at REAL, reviewed_revision TEXT, reviewed_generation INTEGER, reviewed_at REAL,
                submission BLOB, first_seen REAL NOT NULL, last_seen REAL NOT NULL, last_changed REAL,
                renamed_from TEXT, renamed_at REAL, deleted_at REAL, excluded_at REAL, unavailable BLOB,
                PRIMARY KEY (library, path)
            ) WITHOUT ROWID
            """)
            try run("""
            CREATE TABLE retained (
                library TEXT NOT NULL, path TEXT NOT NULL, file TEXT NOT NULL UNIQUE, bytes INTEGER NOT NULL CHECK (bytes >= 0),
                captured REAL NOT NULL, digest TEXT NOT NULL, PRIMARY KEY (library, path),
                FOREIGN KEY (library, path) REFERENCES documents ON DELETE CASCADE
            ) WITHOUT ROWID
            """)
            try run("CREATE INDEX oldest_snapshot ON retained(captured, library, path)")
            try run("""
            CREATE TABLE retention (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                count INTEGER NOT NULL CHECK (count >= 0), bytes INTEGER NOT NULL CHECK (bytes >= 0)
            )
            """)
            try run("INSERT INTO retention VALUES (1, 0, 0)")
            // References are immutable; replacements and moves remove the old keys
            // first. Cascading a library deletion updates the same totals.
            try run("""
            CREATE TRIGGER retain_source AFTER INSERT ON retained BEGIN
                UPDATE retention SET count = count + 1, bytes = bytes + NEW.bytes WHERE id = 1;
            END
            """)
            try run("""
            CREATE TRIGGER release_source AFTER DELETE ON retained BEGIN
                UPDATE retention SET count = count - 1, bytes = bytes - OLD.bytes WHERE id = 1;
            END
            """)
            try run("""
            CREATE TABLE history (sequence INTEGER PRIMARY KEY, library TEXT NOT NULL REFERENCES libraries ON DELETE CASCADE,
                                  event BLOB NOT NULL)
            """)
            try run("CREATE INDEX library_history ON history(library, sequence)")
            try run("""
            CREATE TABLE pending_renames (
                sequence INTEGER PRIMARY KEY, library TEXT NOT NULL REFERENCES libraries ON DELETE CASCADE,
                operation TEXT NOT NULL UNIQUE, summary BLOB NOT NULL
            )
            """)
            try run("CREATE INDEX library_renames ON pending_renames(library, sequence)")
            try run("PRAGMA user_version = \(Self.schemaVersion)")
        }
    }

    /// PRAGMA data_version changes only when a different connection commits.
    var dataVersion: Int { get throws { try integer("PRAGMA data_version") } }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try validateFile()
        try run("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try validateFile()
            try run("COMMIT")
            return result
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    func integer(_ sql: String, _ values: [Value] = []) throws -> Int {
        var value: Int?
        try run(sql, values) { value = Int($0.int64(0)) }
        guard let value else { throw corrupt("Missing Inbox counter.") }
        return value
    }

    enum Value {
        case text(String)
        case integer(Int64)
        case real(Double)
        case data(Data)
        case null

        static func string(_ value: String?) -> Value { value.map(text) ?? .null }
        static func date(_ value: Date?) -> Value { value.map { .real($0.timeIntervalSinceReferenceDate) } ?? .null }
        static func unsigned(_ value: UInt64?) -> Value { value.map { .integer(Int64(bitPattern: $0)) } ?? .null }
    }

    func encoded(_ record: (some Encodable)?) throws -> Value {
        guard let record else { return .null }
        do { return try .data(encoder.encode(record)) }
        catch {
            throw ReviewStoreError.storageIOFailure(operation: "encode record", path: url.path,
                                                    underlyingDescription: "Invalid Inbox record.")
        }
    }

    func decoded<T: Decodable>(_ row: Row, _ column: Int32, as _: T.Type = T.self) throws -> T {
        guard let bytes = sqlite3_column_blob(row.statement, column) else { throw corrupt("Missing Inbox record.") }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(row.statement, column)))
        do { return try decoder.decode(T.self, from: data) }
        catch { throw corrupt("Invalid Inbox record.") }
    }

    struct Row {
        fileprivate let statement: OpaquePointer
        func isNull(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) == SQLITE_NULL }
        func int64(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
        func unsigned(_ column: Int32) -> UInt64? { isNull(column) ? nil : UInt64(bitPattern: int64(column)) }
        func text(_ column: Int32) -> String { SearchDatabase.text(statement, column) }
        func string(_ column: Int32) -> String? { isNull(column) ? nil : text(column) }
        func date(_ column: Int32) -> Date? {
            isNull(column) ? nil : Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, column))
        }
    }

    /// All callers supply fixed SQL. Reuse prepared statements across a large baseline.
    func run(_ sql: String, _ values: [Value] = [], row: ((Row) throws -> Void)? = nil) throws {
        let statement: OpaquePointer
        if let cached = statements[sql] {
            statement = cached
        } else {
            var prepared: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &prepared, nil) == SQLITE_OK, let prepared else {
                throw Self.sqliteError(url, code: sqlite3_errcode(handle))
            }
            statement = prepared
            statements[sql] = prepared
        }
        defer {
            fullScanSteps += Int(sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_FULLSCAN_STEP, 1))
            sorts += Int(sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_SORT, 1))
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let code: Int32
            switch value {
            case .text(let text):
                code = text.withCString { sqlite3_bind_text64(statement, index, $0, UInt64(text.utf8.count), transient, UInt8(SQLITE_UTF8)) }
            case .integer(let integer):
                code = sqlite3_bind_int64(statement, index, integer)
            case .real(let real):
                code = sqlite3_bind_double(statement, index, real)
            case .data(let data):
                code = data.withUnsafeBytes { sqlite3_bind_blob64(statement, index, $0.baseAddress, UInt64($0.count), transient) }
            case .null:
                code = sqlite3_bind_null(statement, index)
            }
            guard code == SQLITE_OK else { throw Self.sqliteError(url, code: code) }
        }
        while true {
            let code = sqlite3_step(statement)
            switch code {
            case SQLITE_ROW: try row?(Row(statement: statement))
            case SQLITE_DONE: return
            default: throw Self.sqliteError(url, code: code)
            }
        }
    }

    func corrupt(_ reason: String) -> ReviewStoreError {
        .corruptedStateFile(path: url.path, underlyingDescription: reason)
    }

    private static func io(_ url: URL, _ operation: String) -> ReviewStoreError {
        .storageIOFailure(operation: operation, path: url.path, underlyingDescription: AppStateFileStorage.posixErrorDescription(errno))
    }

    private static func sqliteError(_ url: URL, code: Int32) -> ReviewStoreError {
        // sqlite3_errmsg can contain query data or arbitrary trigger text. Never expose it.
        let message = sqlite3_errstr(code).map { String(cString: $0) } ?? "SQLite error \(code)"
        switch code & 0xff {
        case SQLITE_NOTADB, SQLITE_CORRUPT, SQLITE_FORMAT:
            return .corruptedStateFile(path: url.path, underlyingDescription: message)
        default:
            return .storageIOFailure(operation: "access database", path: url.path, underlyingDescription: message)
        }
    }
}
