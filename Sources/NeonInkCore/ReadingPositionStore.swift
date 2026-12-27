import Darwin
import Foundation
import os

package extension PersistenceStore {
    var positionsDatabaseURL: URL {
        let name = fileURL.lastPathComponent
        let sibling = name == "state.json" ? "positions.sqlite" : name + ".positions.sqlite"
        return fileURL.deletingLastPathComponent().appendingPathComponent(sibling, isDirectory: false)
    }
}

/// All operations enter the same FIFO, including explicit saves submitted synchronously
/// from the reader. A later move or purge cannot be overtaken by a delayed write.
package final class ReadingPositionStore: Sendable {
    package struct Rename: Sendable {
        let paths: [DocumentID: DocumentID]
        let libraryID: UUID
        let operationID: UUID?
        let stagedAt: Date?

        package init(_ paths: [DocumentID: DocumentID], in libraryID: UUID, operationID: UUID?, stagedAt: Date?) {
            self.paths = paths
            self.libraryID = libraryID
            self.operationID = operationID
            self.stagedAt = stagedAt
        }
    }

    private let queue = DispatchQueue(label: "app.neonink.reading-positions", qos: .userInitiated)
    private let storage: OSAllocatedUnfairLock<Storage>

    package init(databaseURL: URL) {
        // The non-Sendable SQLite connection is created inside withLock on the
        // serial queue. Only Sendable results can leave the locked operation.
        storage = OSAllocatedUnfairLock(uncheckedState: Storage(url: databaseURL))
    }

    package func anchor(for id: DocumentID) async throws -> ReadingAnchor? {
        try await perform { try $0.anchor(for: id) }
    }

    package func contains(_ id: DocumentID) async throws -> Bool {
        try await perform { try $0.contains(id) }
    }

    package func save(_ changes: [DocumentID: ReadingAnchor], at date: Date = Date()) async throws {
        try await perform { try $0.save(changes, at: date) }
    }

    /// Submit before returning to the event loop. Only termination needs a synchronous drain.
    package func enqueue(_ changes: [DocumentID: ReadingAnchor], after retry: Rename? = nil,
                         onError: @escaping @MainActor @Sendable (Error) -> Void) {
        queue.async { [self, date = Date()] in
            do {
                try storage.withLock { storage in
                    if let retry { try storage.move(retry) }
                    try storage.save(changes, at: date)
                }
            } catch {
                Task { @MainActor in onError(error) }
            }
        }
    }

    package func waitForWrites() {
        queue.sync {}
    }

    package func applyRenames(_ rename: Rename) async throws {
        try await perform { try $0.move(rename) }
    }

    package func removeLibrary(_ id: UUID) async throws {
        try await perform { try $0.removeLibrary(id) }
    }

    private func perform<T: Sendable>(_ operation: @escaping @Sendable (inout Storage) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result { try storage.withLock { try operation(&$0) } })
            }
        }
    }

    private struct Storage {
        let url: URL
        var connection: (database: SearchDatabase, identity: FilesystemIdentity)?
        var uncommitted: [DocumentID: (anchor: ReadingAnchor, date: Date)] = [:]

        /// Reading the first note, checking a name and retiring a library must not create a
        /// private database. In particular, an unreadable file is never treated as missing.
        private func identity(in directory: Int32) throws -> FilesystemIdentity? {
            var info = stat()
            if Darwin.fstatat(directory, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                return nil
            }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw CocoaError(.fileReadUnknown) }
            return DocumentFileStat(info, writeGeneration: nil).identity
        }

        mutating func open(create: Bool) throws -> SearchDatabase? {
            guard let directory = try AppStateFileStorage.openBaseDirectory(
                at: url.deletingLastPathComponent(), createIfMissing: create
            ) else {
                connection = nil
                return nil
            }
            defer { Darwin.close(directory) }
            var original = try identity(in: directory)
            if let connection, original == connection.identity { return connection.database }
            connection = nil
            if original == nil {
                guard create else { return nil }
                // Anchors can include a passage from a private note. Give SQLite and
                // its journals an owner-only file before opening the first connection.
                let fd = Darwin.openat(directory, url.lastPathComponent, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                if fd >= 0 { Darwin.close(fd) }
                else if errno != EEXIST { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                original = try identity(in: directory)
            }

            let db = try SearchDatabase(url: url)
            guard let opened = try identity(in: directory), original == opened else { throw POSIXError(.ESTALE) }
            var version: Int64 = 0
            try db.run("PRAGMA user_version") { version = SearchDatabase.int64($0, 0) }
            if version == 0, create {
                var empty = true
                try db.run("SELECT 1 FROM sqlite_schema LIMIT 1") { _ in empty = false }
                guard empty else { throw CocoaError(.fileReadCorruptFile) }
                try db.run("PRAGMA journal_mode = WAL")
                try db.transaction {
                    try db.run("""
                    CREATE TABLE IF NOT EXISTS positions (
                        library TEXT NOT NULL, path TEXT NOT NULL, anchor TEXT NOT NULL, written INTEGER NOT NULL,
                        PRIMARY KEY (library, path)
                    ) WITHOUT ROWID
                    """)
                    try db.run("""
                    CREATE TABLE IF NOT EXISTS position_moves (
                        library TEXT PRIMARY KEY, operation TEXT NOT NULL
                    ) WITHOUT ROWID
                    """)
                    try db.run("PRAGMA user_version = 1")
                }
            } else if version != 1 {
                throw CocoaError(.fileReadCorruptFile)
            }
            try db.run("PRAGMA synchronous = FULL")
            connection = (db, opened)
            return db
        }

        mutating func anchor(for id: DocumentID) throws -> ReadingAnchor? {
            if let change = uncommitted[id] { return change.anchor }
            guard let db = try open(create: false) else { return nil }
            var payload: String?
            try db.run("SELECT anchor FROM positions WHERE library = ? AND path = ?", id.positionKey) {
                payload = SearchDatabase.text($0, 0)
            }
            guard let payload else { return nil }
            return try JSONDecoder().decode(ReadingAnchor.self, from: Data(payload.utf8))
        }

        mutating func contains(_ id: DocumentID) throws -> Bool {
            if uncommitted[id] != nil { return true }
            guard let db = try open(create: false) else { return false }
            var found = false
            try db.run("SELECT 1 FROM positions WHERE library = ? AND path = ?", id.positionKey) { _ in found = true }
            return found
        }

        mutating func save(_ changes: [DocumentID: ReadingAnchor], at date: Date) throws {
            for (id, anchor) in changes { uncommitted[id] = (anchor, date) }
            try flush()
        }

        /// Keep failed writes available for reads and the next flush. A newer sample for
        /// the same document supersedes an unsaved one, including during error recovery.
        mutating func flush() throws {
            guard !uncommitted.isEmpty, let db = try open(create: true) else { return }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            do {
                try db.transaction {
                    for (id, change) in uncommitted {
                        let anchor = try String(decoding: encoder.encode(change.anchor), as: UTF8.self)
                        try db.run("""
                        INSERT INTO positions(library, path, anchor, written) VALUES (?, ?, ?, ?)
                        ON CONFLICT(library, path) DO UPDATE SET anchor = excluded.anchor, written = excluded.written
                        WHERE positions.anchor != excluded.anchor
                        """, bindings: id.positionKey.map(SQLiteBinding.text) + [.text(anchor), .int64(Self.timestamp(change.date))])
                    }
                }
                uncommitted.removeAll()
            } catch {
                connection = nil
                throw error
            }
        }

        /// Snapshot the sources before vacating any paths, including destinations
        /// with stale history. A newer visit to a reused path wins during recovery.
        mutating func move(_ rename: Rename) throws {
            let libraryID = rename.libraryID
            let moves = rename.paths.filter { $0.key.libraryID == libraryID && $0.value.libraryID == libraryID && $0.key != $0.value }
            guard !moves.isEmpty else { return }
            guard Set(moves.values).count == moves.count else { throw CocoaError(.fileReadCorruptFile) }
            try flush()
            guard let db = try open(create: false) else { return }
            let library = libraryID.uuidString
            let operationID = rename.operationID
            let cutoff = try rename.stagedAt.map(Self.timestamp) ?? Int64.max
            try db.transaction {
                if let operationID {
                    var applied = false
                    try db.run("SELECT 1 FROM position_moves WHERE library = ? AND operation = ?", [library, operationID.uuidString]) { _ in applied = true }
                    if applied { return }
                }
                var moved: [DocumentID: (String, Int64)] = [:]
                for (source, target) in moves {
                    try db.run("SELECT anchor, written FROM positions WHERE library = ? AND path = ? AND written <= ?",
                               bindings: source.positionKey.map(SQLiteBinding.text) + [.int64(cutoff)]) {
                        moved[target] = (SearchDatabase.text($0, 0), SearchDatabase.int64($0, 1))
                    }
                }
                for id in Set(moves.keys).union(moves.values) {
                    try db.run("DELETE FROM positions WHERE library = ? AND path = ? AND written <= ?",
                               bindings: id.positionKey.map(SQLiteBinding.text) + [.int64(cutoff)])
                }
                for (id, row) in moved {
                    try db.run("INSERT OR IGNORE INTO positions(library, path, anchor, written) VALUES (?, ?, ?, ?)",
                               bindings: id.positionKey.map(SQLiteBinding.text) + [.text(row.0), .int64(row.1)])
                }
                // Only the Inbox's oldest pending operation can run for a library.
                if let operationID {
                    try db.run("INSERT OR REPLACE INTO position_moves(library, operation) VALUES (?, ?)", [library, operationID.uuidString])
                }
            }
        }

        mutating func removeLibrary(_ id: UUID) throws {
            uncommitted = uncommitted.filter { $0.key.libraryID != id }
            guard let db = try open(create: false) else { return }
            try db.transaction {
                try db.run("DELETE FROM positions WHERE library = ?", [id.uuidString])
                try db.run("DELETE FROM position_moves WHERE library = ?", [id.uuidString])
            }
        }

        static func timestamp(_ date: Date) throws -> Int64 {
            let microseconds = (date.timeIntervalSinceReferenceDate * 1_000_000).rounded(.towardZero)
            guard let value = Int64(exactly: microseconds) else { throw CocoaError(.fileReadCorruptFile) }
            return value
        }
    }
}

private extension DocumentID {
    /// Match Swift String equality even when a filesystem returns decomposed names.
    var positionKey: [String] { [libraryID.uuidString, relativePath.precomposedStringWithCanonicalMapping] }
}
