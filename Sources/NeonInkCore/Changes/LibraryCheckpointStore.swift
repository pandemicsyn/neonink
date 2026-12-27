import Darwin
import Foundation
import SQLite3

package extension PersistenceStore {
    var checkpointURL: URL {
        let name = fileURL.lastPathComponent
        return fileURL.deletingLastPathComponent()
            .appendingPathComponent(name == "state.json" ? "checkpoints.sqlite" : name + ".checkpoints.sqlite")
    }
}

/// A hint for the next verified scan, never authority for a read, write or approval.
/// Each operation opens the current database so a lost cache cannot leave a writer
/// appending to an unlinked file. Only scan checkpoints live here.
package actor LibraryCheckpointStore {
    package struct Restored: Sendable {
        package let generation: UUID
        package let baseline: LibraryBaseline
    }

    private struct Scope: Codable {
        let identity: LibraryRootIdentity
        let exclusions: [String]

        init?(_ library: LibraryRecord) {
            guard let root = library.rootIdentity ?? LibraryRootIdentity.capture(at: library.rootURL) else { return nil }
            identity = root
            exclusions = library.exclusions.sorted()
        }

        /// The same volume can get a new device number after a remount.
        func matches(_ saved: Scope) -> Bool {
            identity.matches(saved.identity) && exclusions == saved.exclusions
        }
    }

    private enum Failure: Error { case invalidInventory, unsupportedFormat, invalidFile }

    private let url: URL
    private var removed: Set<UUID> = []
    private let beforeLoad: (@Sendable () -> Void)?
    private let beforeCommit: (@Sendable () throws -> Void)?

    package init(persistence: PersistenceStore, beforeLoad: (@Sendable () -> Void)? = nil, beforeCommit: (@Sendable () throws -> Void)? = nil) {
        url = persistence.checkpointURL
        self.beforeLoad = beforeLoad
        self.beforeCommit = beforeCommit
    }

    package func load(for library: LibraryRecord) throws -> Restored? {
        guard !removed.contains(library.id), library.pendingReviewReset == nil,
              FileManager.default.fileExists(atPath: url.path), let scope = Scope(library) else { return nil }
        beforeLoad?()
        return try withDatabase { database in
            let key = library.id.uuidString
            return try database.transaction {
                var header: (UUID, Int64, LibraryBaseline.Availability)?
                try database.run("SELECT generation, scope, fileCount, availability FROM checkpoints WHERE library=?", [key]) { row in
                    let decoder = JSONDecoder()
                    let saved = try decoder.decode(Scope.self, from: Data(SQLiteConnection.text(row, 1).utf8))
                    guard scope.matches(saved), let generation = UUID(uuidString: SQLiteConnection.text(row, 0)) else { return }
                    let availability = try decoder.decode(LibraryBaseline.Availability.self, from: Data(SQLiteConnection.text(row, 3).utf8))
                    header = (generation, SQLiteConnection.int64(row, 2), availability)
                }
                guard let (generation, count, availability) = header else { return nil }
                var records: [DocumentID: DocumentRevisionMetadata] = [:]
                try database.run("""
                SELECT path, revision, size, device, inode, modified, seconds, nanos, inodeGeneration, writeGeneration
                FROM files WHERE library=?
                """, [key]) { row in
                    try Task.checkCancellation()
                    let record = try Self.decode(row, libraryID: library.id)
                    guard records.updateValue(record, forKey: record.documentID) == nil else { throw Failure.invalidInventory }
                }
                guard count == records.count else { throw Failure.invalidInventory }
                let baseline = LibraryBaseline(libraryID: library.id, documents: records, availability: availability)
                return Restored(generation: generation, baseline: baseline)
            }
        }
    }

    /// Only patch a predecessor that this app actually published and committed. A
    /// dropped update, interrupted commit or cache replacement forces a complete write.
    @discardableResult
    package func save(
        _ baseline: LibraryBaseline, for library: LibraryRecord,
        replacing generation: UUID? = nil, previous: LibraryBaseline? = nil, replacements: Set<DocumentID>? = nil
    ) throws -> UUID? {
        let id = library.id
        guard !removed.contains(id), library.pendingReviewReset == nil, let scope = Scope(library) else { return nil }
        guard baseline.libraryID == id else { throw Failure.invalidInventory }
        try Task.checkCancellation()
        return try withDatabase { database in
            let key = id.uuidString
            return try database.transaction {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let scopeText = try String(decoding: encoder.encode(scope), as: UTF8.self)
                var matches = false
                var needsScopeUpdate = false
                if let generation {
                    try database.run("SELECT scope FROM checkpoints WHERE library=? AND generation=?", [key, generation.uuidString]) { row in
                        let encoded = SQLiteConnection.text(row, 0)
                        if encoded == scopeText {
                            matches = true
                        } else if let saved = try? JSONDecoder().decode(Scope.self, from: Data(encoded.utf8)), scope.matches(saved) {
                            matches = true
                            needsScopeUpdate = true
                        }
                    }
                }
                let next = UUID()
                if matches, let replacements {
                    try Self.upsert(replacements, from: baseline, in: database)
                    try database.run("UPDATE checkpoints SET generation=?, scope=? WHERE library=?", [next.uuidString, scopeText, key])
                } else {
                    if matches, let previous, previous.libraryID == id {
                        let deleted = previous.documents.keys.filter { old in
                            guard let new = baseline.documents[old] else { return true }
                            return !old.relativePath.utf8.elementsEqual(new.documentID.relativePath.utf8)
                        }
                        let updated = baseline.documents.keys.filter { new in
                            guard let old = previous.documents[new] else { return true }
                            return old != baseline.documents[new] || !old.documentID.relativePath.utf8.elementsEqual(new.relativePath.utf8)
                        }
                        if !needsScopeUpdate, deleted.isEmpty, updated.isEmpty,
                           LibraryBaseline.Availability(previous) == LibraryBaseline.Availability(baseline) {
                            return generation
                        }
                        try database.runBatch("DELETE FROM files WHERE library=? AND path=?", rows: deleted) { [.text(key), .text($0.relativePath)] }
                        try Self.upsert(updated, from: baseline, in: database)
                    } else {
                        try database.run("DELETE FROM files WHERE library=?", [key])
                        try Self.upsert(baseline.documents.keys, from: baseline, in: database)
                    }
                    let availability = try String(decoding: encoder.encode(LibraryBaseline.Availability(baseline)), as: UTF8.self)
                    try database.run("""
                    INSERT OR REPLACE INTO checkpoints (library, generation, scope, fileCount, availability)
                    VALUES (?, ?, ?, ?, ?)
                    """, bindings: [.text(key), .text(next.uuidString), .text(scopeText), .int64(Int64(baseline.documents.count)), .text(availability)])
                }
                try Task.checkCancellation()
                try beforeCommit?()
                return next
            }
        }
    }

    package func remove(_ id: UUID) throws {
        removed.insert(id)
        guard let directory = try AppStateFileStorage.openBaseDirectory(at: url.deletingLastPathComponent(), createIfMissing: false) else { return }
        defer { Darwin.close(directory) }
        let name = url.lastPathComponent
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw Failure.invalidFile
        }
        if info.st_mode & S_IFMT == S_IFLNK || (info.st_mode & S_IFMT == S_IFREG && info.st_nlink > 1) {
            // Remove just the cache directory entry. Never open a linked target.
            guard unlinkat(directory, name, 0) == 0 else { throw Failure.invalidFile }
            return
        }
        try withDatabase { database in
            try database.transaction {
                try database.run("DELETE FROM files WHERE library=?", [id.uuidString])
                try database.run("DELETE FROM checkpoints WHERE library=?", [id.uuidString])
            }
        }
    }

    private func withDatabase<T>(retry: Bool = true, _ operation: (SQLiteConnection) throws -> T) throws -> T {
        guard let directory = try AppStateFileStorage.openBaseDirectory(at: url.deletingLastPathComponent(), createIfMissing: true)
        else { throw Failure.invalidFile }
        defer { Darwin.close(directory) }
        let name = url.lastPathComponent
        // Closing an extra descriptor for an active database could release this process's POSIX locks.
        let fd = Darwin.openat(directory, name, O_WRONLY | O_NOFOLLOW | O_CLOEXEC | O_CREAT | O_EXCL, 0o600)
        if fd >= 0 { Darwin.close(fd) }
        else if errno != EEXIST { throw Failure.invalidFile }
        var original = stat()
        guard fstatat(directory, name, &original, AT_SYMLINK_NOFOLLOW) == 0,
              original.st_mode & S_IFMT == S_IFREG, original.st_nlink == 1 else {
            throw Failure.invalidFile
        }
        for suffix in ["-journal", "-shm", "-wal"] {
            var sidecar = stat()
            if fstatat(directory, name + suffix, &sidecar, AT_SYMLINK_NOFOLLOW) == 0 {
                guard sidecar.st_mode & S_IFMT == S_IFREG, sidecar.st_nlink == 1 else { throw Failure.invalidFile }
            } else if errno != ENOENT { throw Failure.invalidFile }
        }
        do {
            // Cover page faults while reading, writing and removing rows, as well as schema errors.
            return try operation(openSchema())
        } catch {
            let invalid = (error as? SearchDatabaseError)?.isCorruption == true ||
                (error as? Failure) == .unsupportedFormat
            guard retry, invalid else { throw error }
            var current = stat()
            guard fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0, current.st_nlink == 1,
                  current.st_dev == original.st_dev, current.st_ino == original.st_ino else { throw error }
            for suffix in ["-journal", "-shm", "-wal", ""] {
                AppStateFileStorage.unlinkRegularFile(named: name + suffix, inDirectoryFD: directory)
            }
            // A new database cannot match the predecessor, so a save retries as a full write.
            return try withDatabase(retry: false, operation)
        }
    }

    private func openSchema() throws -> SQLiteConnection {
        let db = try SQLiteConnection(url: url)
        var version: Int64 = 0
        try db.run("PRAGMA user_version") { version = SQLiteConnection.int64($0, 0) }
        guard version == 0 || version == 1 else { throw Failure.unsupportedFormat }
        if version == 0 {
            try db.transaction {
                try db.run("""
                CREATE TABLE IF NOT EXISTS checkpoints (
                    library TEXT PRIMARY KEY, generation TEXT NOT NULL, scope TEXT NOT NULL,
                    fileCount INTEGER NOT NULL, availability TEXT NOT NULL
                ) WITHOUT ROWID
                """)
                try db.run("""
                CREATE TABLE IF NOT EXISTS files (
                    library TEXT NOT NULL, path TEXT NOT NULL, revision TEXT NOT NULL, size INTEGER NOT NULL,
                    device INTEGER, inode INTEGER, modified INTEGER, seconds INTEGER, nanos INTEGER,
                    inodeGeneration INTEGER, writeGeneration INTEGER, PRIMARY KEY(library, path)
                ) WITHOUT ROWID
                """)
                try db.run("PRAGMA user_version=1")
            }
        }
        do {
            try db.run("SELECT library,generation,scope,fileCount,availability FROM checkpoints LIMIT 0")
            try db.run("SELECT library,path,revision,size,device,inode,modified,seconds,nanos,inodeGeneration,writeGeneration FROM files LIMIT 0")
        } catch let error as SearchDatabaseError where error.code == SQLITE_ERROR {
            throw Failure.unsupportedFormat
        }
        return db
    }

    private static func upsert(_ ids: some Sequence<DocumentID>, from baseline: LibraryBaseline, in database: SQLiteConnection) throws {
        let library = baseline.libraryID.uuidString
        try database.runBatch("""
        INSERT OR REPLACE INTO files
            (library, path, revision, size, device, inode, modified, seconds, nanos, inodeGeneration, writeGeneration)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """, rows: ids) { id in
            guard let record = baseline.documents[id], id == record.documentID, id.libraryID == baseline.libraryID else {
                throw Failure.invalidInventory
            }
            let identity = record.filesystemIdentity
            let version = record.fileVersion
            // Preserve full unsigned file numbers and the exact Date bits across a relaunch.
            return [
                .text(library), .text(record.documentID.relativePath), .text(record.revision), .int64(record.fileSize),
                identity.map { .int64(Int64(bitPattern: $0.systemNumber)) } ?? .null,
                identity.map { .int64(Int64(bitPattern: $0.fileNumber)) } ?? .null,
                record.modifiedAt.map { .int64(Int64(bitPattern: $0.timeIntervalSinceReferenceDate.bitPattern)) } ?? .null,
                version.map { .int64(Int64($0.modifiedSeconds)) } ?? .null,
                version.map { .int64(Int64($0.modifiedNanoseconds)) } ?? .null,
                version.map { .int64(Int64($0.inodeGeneration)) } ?? .null,
                version?.writeGeneration.map { .int64(Int64($0)) } ?? .null
            ]
        }
    }

    private static func decode(_ row: OpaquePointer, libraryID: UUID) throws -> DocumentRevisionMetadata {
        func number(_ column: Int32) -> Int64? {
            sqlite3_column_type(row, column) == SQLITE_INTEGER ? sqlite3_column_int64(row, column) : nil
        }
        let path = SQLiteConnection.text(row, 0)
        let revision = SQLiteConnection.text(row, 1)
        guard let size = number(2), size >= 0, !path.isEmpty, DocumentRevisionHasher.isValidRevision(revision) else {
            throw Failure.invalidInventory
        }
        let id = DocumentID(libraryID: libraryID, relativePath: path)
        let identity: FilesystemIdentity?
        if let device = number(3), let inode = number(4) {
            identity = FilesystemIdentity(systemNumber: UInt64(bitPattern: device), fileNumber: UInt64(bitPattern: inode))
        } else {
            identity = nil
        }
        let date = number(5).map { Date(timeIntervalSinceReferenceDate: Double(bitPattern: UInt64(bitPattern: $0))) }
        var record = DocumentRevisionMetadata(documentID: id, revision: revision, filesystemIdentity: identity, fileSize: size, modifiedAt: date)
        if let seconds = number(6), let nanos = number(7), (0..<1_000_000_000).contains(nanos),
           let inode = number(8).flatMap(UInt32.init(exactly:)), let writes = number(9).flatMap(UInt32.init(exactly:)) {
            record.fileVersion = DocumentFileVersion(modifiedSeconds: Int(seconds), modifiedNanoseconds: Int(nanos),
                                                     inodeGeneration: inode, writeGeneration: writes)
        }
        return record
    }
}
