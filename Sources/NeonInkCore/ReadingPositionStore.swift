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
        package let paths: [DocumentID: DocumentID]
        package let published: [DocumentID: DocumentID]?
        package let libraryID: UUID
        package let operationID: UUID?
        package let stagedAt: Date?

        package func touches(_ id: DocumentID) -> Bool {
            paths[id] != nil || paths.values.contains(id) || published?[id] != nil || published?.values.contains(id) == true
        }

        package init(_ paths: [DocumentID: DocumentID], in libraryID: UUID, operationID: UUID?, stagedAt: Date?,
                     published: [DocumentID: DocumentID]? = nil) {
            self.paths = paths
            self.published = published
            self.libraryID = libraryID
            self.operationID = operationID
            self.stagedAt = stagedAt
        }
    }

    package typealias Sample = (anchor: ReadingAnchor, date: Date)
    package typealias Held = (sample: Sample, after: Rename)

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

    package func conflicts(with paths: NoteMovePaths) async throws -> Bool {
        try await perform { try $0.conflicts(with: paths) }
    }

    package func save(_ changes: [DocumentID: ReadingAnchor], at date: Date = Date()) async throws {
        try await perform { try $0.save(changes.mapValues { ($0, date) }) }
    }

    /// Use the visit time, not the debounce or quit time, to order a sample
    /// against a move that was observed before its receipt could be written.
    package func enqueue(samples: [DocumentID: Sample], onError: @escaping @MainActor @Sendable (Error) -> Void) {
        queue.async { [self] in
            do {
                try storage.withLock { try $0.save(samples) }
            } catch {
                Task { @MainActor in onError(error) }
            }
        }
    }

    /// Commit the samples separately. Even if the move still fails on quit,
    /// replay can install each sample immediately after its own move.
    package func enqueueHeld(_ changes: [DocumentID: Held], retrying receipts: [Rename],
                             onError: @escaping @MainActor @Sendable (Error) -> Void) {
        queue.async { [self] in
            do {
                try storage.withLock { storage in
                    try storage.stage(changes)
                    for receipt in receipts { try storage.move(receipt) }
                }
            } catch {
                Task { @MainActor in onError(error) }
            }
        }
    }

    package func heldMoves(in libraryID: UUID) async throws -> [Rename] {
        try await perform { try $0.heldMoves(in: libraryID) }
    }

    package func completedMoves(in libraryID: UUID, among operations: [UUID]) async throws -> Set<UUID> {
        try await perform { storage in
            guard let db = try storage.open(create: false) else { return [] }
            return try Set(operations.filter { try Storage.applied($0, in: libraryID, db: db) })
        }
    }

    package func heldAnchor(for id: DocumentID, after move: Rename) async throws -> ReadingAnchor? {
        try await perform { try $0.heldAnchor(for: id, after: move) }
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
        var uncommitted: [DocumentID: Sample] = [:]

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

        mutating func open(create: Bool, readOnly: Bool = false) throws -> SearchDatabase? {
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

            let db = try SearchDatabase(url: url, readOnly: readOnly)
            guard let opened = try identity(in: directory), original == opened else { throw POSIXError(.ESTALE) }
            var version: Int64 = 0
            try db.run("PRAGMA user_version") { version = SearchDatabase.int64($0, 0) }
            // Move previews must not create or migrate a position store.
            if readOnly {
                guard version == 2 else { throw CocoaError(.fileReadUnknown) }
                return db
            }
            if version == 0 {
                var empty = true
                try db.run("SELECT 1 FROM sqlite_schema LIMIT 1") { _ in empty = false }
                guard empty else { throw CocoaError(.fileReadCorruptFile) }
                // The process may have stopped after creating the owner-only
                // file, but before SQLite committed its first transaction.
                guard create else { return nil }
                try db.run("PRAGMA journal_mode = WAL")
            }
            if version == 0 || version == 1 {
                try db.transaction {
                    try db.run("PRAGMA user_version") { version = SearchDatabase.int64($0, 0) }
                    if version == 2 { return }
                    if version == 0 {
                        try db.run("""
                        CREATE TABLE positions (
                            library TEXT NOT NULL, path TEXT NOT NULL, anchor TEXT NOT NULL, written INTEGER NOT NULL,
                            PRIMARY KEY (library, path)
                        ) WITHOUT ROWID
                        """)
                    } else if version == 1 {
                        try db.run("ALTER TABLE position_moves RENAME TO last_position_move")
                    } else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    try db.run("""
                    CREATE TABLE position_moves (
                        library TEXT NOT NULL, operation TEXT NOT NULL, PRIMARY KEY (library, operation)
                    ) WITHOUT ROWID
                    """)
                    if version == 1 {
                        try db.run("INSERT INTO position_moves SELECT library, operation FROM last_position_move")
                        try db.run("DROP TABLE last_position_move")
                    }
                    try db.run("""
                    CREATE TABLE held_positions (
                        id INTEGER PRIMARY KEY,
                        library TEXT NOT NULL, path TEXT NOT NULL, anchor TEXT NOT NULL, written INTEGER NOT NULL,
                        operation TEXT NOT NULL, source TEXT NOT NULL, target TEXT NOT NULL,
                        UNIQUE (library, path, operation, source, target)
                    )
                    """)
                    try db.run("PRAGMA user_version = 2")
                }
            } else if version != 2 {
                throw CocoaError(.fileReadCorruptFile)
            }
            try db.run("PRAGMA synchronous = FULL")
            connection = (db, opened)
            return db
        }

        mutating func anchor(for id: DocumentID) throws -> ReadingAnchor? {
            if let change = uncommitted[id] { return change.anchor }
            guard let db = try open(create: false) else { return nil }
            var anchor: ReadingAnchor?
            try db.run("SELECT anchor FROM positions WHERE library = ? AND path = ?", id.positionKey) {
                anchor = try Self.decodeAnchor($0)
            }
            return anchor
        }

        mutating func heldAnchor(for id: DocumentID, after move: Rename) throws -> ReadingAnchor? {
            guard let db = try open(create: false) else { return nil }
            var anchor: ReadingAnchor?
            try db.run("SELECT anchor, operation, source, target FROM held_positions WHERE library = ? AND path = ? ORDER BY written, id", id.positionKey) {
                // A newer move can already have reused the same path.
                if Self.matches($0, move) { anchor = try Self.decodeAnchor($0) }
            }
            return anchor
        }

        private static func decodeAnchor(_ row: OpaquePointer) throws -> ReadingAnchor {
            try JSONDecoder().decode(ReadingAnchor.self, from: Data(SearchDatabase.text(row, 0).utf8))
        }

        private static func matches(_ row: OpaquePointer, _ move: Rename) -> Bool {
            let operation = SearchDatabase.text(row, 1)
            if !operation.isEmpty { return operation == move.operationID?.uuidString }
            let source = DocumentID(libraryID: move.libraryID, relativePath: SearchDatabase.text(row, 2))
            let target = DocumentID(libraryID: move.libraryID, relativePath: SearchDatabase.text(row, 3))
            return move.paths[source] == target
        }

        mutating func conflicts(with paths: NoteMovePaths) throws -> Bool {
            if uncommitted.keys.contains(where: paths.occupiesDestination) { return true }
            guard let db = try open(create: false, readOnly: true) else { return false }
            let library = [paths.libraryID.uuidString]
            var found = false
            // Compare in Swift so non-ASCII filenames follow the volume's
            // case rules too. Never load the private anchor text.
            try db.run("SELECT path FROM positions WHERE library = ?", library) { row in
                if paths.occupiesDestination(SearchDatabase.text(row, 0)) { found = true }
            }
            if found { return true }
            try db.run("SELECT path, source, target FROM held_positions WHERE library = ?", library) { row in
                if (0..<3).contains(where: { paths.contains(SearchDatabase.text(row, $0)) }) { found = true }
            }
            return found
        }

        mutating func contains(_ id: DocumentID) throws -> Bool {
            if uncommitted[id] != nil { return true }
            guard let db = try open(create: false) else { return false }
            var found = false
            try db.run("SELECT 1 FROM positions WHERE library = ? AND path = ?", id.positionKey) { _ in found = true }
            return found
        }

        mutating func save(_ changes: [DocumentID: Sample]) throws {
            uncommitted.merge(changes) { _, latest in latest }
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

        mutating func heldMoves(in libraryID: UUID) throws -> [Rename] {
            guard let db = try open(create: false) else { return [] }
            var held: [Rename] = []
            try db.run("SELECT operation, source, target FROM held_positions WHERE library = ? ORDER BY written, id", [libraryID.uuidString]) {
                let raw = SearchDatabase.text($0, 0)
                let operation = UUID(uuidString: raw)
                guard raw.isEmpty || operation != nil else { throw CocoaError(.fileReadCorruptFile) }
                let source = DocumentID(libraryID: libraryID, relativePath: SearchDatabase.text($0, 1))
                let target = DocumentID(libraryID: libraryID, relativePath: SearchDatabase.text($0, 2))
                held.append(Rename([source: target], in: libraryID, operationID: operation, stagedAt: nil))
            }
            return held
        }

        static func applied(_ operation: UUID, in library: UUID, db: SearchDatabase) throws -> Bool {
            var found = false
            try db.run("SELECT 1 FROM position_moves WHERE library = ? AND operation = ?",
                       [library.uuidString, operation.uuidString]) { _ in found = true }
            return found
        }

        mutating func stage(_ changes: [DocumentID: Held]) throws {
            guard !changes.isEmpty, let db = try open(create: true) else { return }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            try db.transaction {
                for (id, change) in changes {
                    let move = change.after
                    guard id.libraryID == move.libraryID else { throw CocoaError(.fileWriteUnknown) }
                    // Always pick the same edge of a cycle. A reused path can
                    // have different pending samples on consecutive launches.
                    let paths = move.paths[id] != nil || move.paths.values.contains(id) ? move.paths : move.published ?? [:]
                    let source = paths[id] != nil ? id : paths.first(where: { $0.value == id })?.key
                    guard let source, let target = paths[source] else { throw CocoaError(.fileWriteUnknown) }
                    let payload = try String(decoding: encoder.encode(change.sample.anchor), as: UTF8.self)
                    try db.run("""
                    INSERT OR REPLACE INTO held_positions(library, path, anchor, written, operation, source, target)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """, bindings: id.positionKey.map(SQLiteBinding.text) + [
                        .text(payload), .int64(try Self.timestamp(change.sample.date)), .text(move.operationID?.uuidString ?? ""),
                        .text(source.positionPath), .text(target.positionPath)
                    ])
                    // A queued transaction may already have committed while its
                    // main-actor continuation is waiting behind termination.
                    if let operation = move.operationID, try Self.applied(operation, in: id.libraryID, db: db) {
                        try Self.installHeld(row: db.lastID, db: db)
                    }
                }
            }
        }

        private static func installHeld(row: Int64, db: SearchDatabase) throws {
            try db.run("""
            INSERT INTO positions(library, path, anchor, written)
            SELECT library, path, anchor, written FROM held_positions WHERE id = ?
            ON CONFLICT(library, path) DO UPDATE SET anchor = excluded.anchor, written = excluded.written
            WHERE positions.written <= excluded.written
            """, bindings: [.int64(row)])
            try db.run("DELETE FROM held_positions WHERE id = ?", bindings: [.int64(row)])
        }

        /// Snapshot the sources before vacating any paths, including destinations
        /// with stale history. A newer visit to a reused path wins during recovery.
        mutating func move(_ rename: Rename) throws {
            let libraryID = rename.libraryID
            let moves = rename.paths.filter { $0.key.libraryID == libraryID && $0.value.libraryID == libraryID && $0.key != $0.value }
            // An acknowledged publication can have no row movement. Still
            // commit its operation and install its held samples atomically.
            guard !moves.isEmpty || (rename.paths.isEmpty && rename.published?.isEmpty == false) else { return }
            guard let operationID = rename.operationID, Set(moves.values).count == moves.count else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let cutoff = try rename.stagedAt.map(Self.timestamp) ?? Int64.max
            try flush()
            guard let db = try open(create: rename.stagedAt != nil) else { return }
            let library = libraryID.uuidString
            try db.transaction {
                if try Self.applied(operationID, in: libraryID, db: db) { return }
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
                // A held sample already uses the published path. Put it there
                // after this batch, so the next batch can move it normally.
                var ready: [Int64] = []
                try db.run("SELECT id, operation, source, target FROM held_positions WHERE library = ?", [library]) {
                    if Self.matches($0, rename) { ready.append(SearchDatabase.int64($0, 0)) }
                }
                for row in ready { try Self.installHeld(row: row, db: db) }
                try db.run("INSERT INTO position_moves(library, operation) VALUES (?, ?)", [library, operationID.uuidString])
            }
        }

        mutating func removeLibrary(_ id: UUID) throws {
            uncommitted = uncommitted.filter { $0.key.libraryID != id }
            guard let db = try open(create: false) else { return }
            try db.transaction {
                try db.run("DELETE FROM positions WHERE library = ?", [id.uuidString])
                try db.run("DELETE FROM position_moves WHERE library = ?", [id.uuidString])
                try db.run("DELETE FROM held_positions WHERE library = ?", [id.uuidString])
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
    var positionPath: String { relativePath.precomposedStringWithCanonicalMapping }
    var positionKey: [String] { [libraryID.uuidString, positionPath] }
}
