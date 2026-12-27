import Darwin
import Foundation

extension ReviewStoreError {
    static func fileAccess(_ error: Error, operation: String, url: URL) -> Self {
        let detail: String
        switch error {
        case AppStateFileStorageError.ioFailure(_, _, let code, _):
            detail = AppStateFileStorage.posixErrorDescription(code)
        case AppStateFileStorageError.symlinkRefused:
            detail = "Refused a symbolic link."
        case AppStateFileStorageError.notRegularFile:
            detail = "Expected a regular file."
        case AppStateFileStorageError.exceedsLimit:
            detail = "The file exceeded its size limit."
        case let error as POSIXError:
            detail = AppStateFileStorage.posixErrorDescription(error.code.rawValue)
        default:
            detail = "Couldn’t access the private Inbox folder."
        }
        return .storageIOFailure(operation: operation, path: url.path, underlyingDescription: detail)
    }
}

/// The Inbox actor exclusively owns this projection and its SQLite connection.
/// A failed transaction leaves the last committed projection available for queries.
final class ReviewStorageEngine {
    let files: ReviewSnapshotFiles
    let stateFileURL: URL
    private let policy: ReviewRetentionPolicy
    private var database: ReviewDatabase?
    private var version: Int?
    private(set) var libraries: [UUID: ReviewLibrary] = [:]
    private(set) var history: ArraySlice<ReviewHistoryEvent> = []
    private var evicted: Set<DocumentID> = []
    var work = ReviewPersistenceWork()
    var lastWork: ReviewPersistenceWork {
        var result = work
        result.fullScanSteps = database?.fullScanSteps ?? 0
        result.sorts = database?.sorts ?? 0
        return result
    }

    init(directory: URL, policy: ReviewRetentionPolicy) throws {
        files = ReviewSnapshotFiles(directory: directory)
        stateFileURL = directory.appendingPathComponent("review.sqlite", isDirectory: false)
        self.policy = policy
        try prepare()
    }

    /// An empty workspace must stay empty until its first durable operation. A second
    /// store can appear during relaunch or recovery. Refresh before validating a receipt
    /// and check the same version again inside the SQLite write transaction.
    func prepare() throws {
        work = ReviewPersistenceWork()
        if database == nil { database = try ReviewDatabase.open(at: stateFileURL, create: false) }
        guard let database else { return }
        database.resetWorkCounts()
        try database.validateFile()
        if try database.dataVersion != version { try load(database) }
    }

    func takeEvictedSnapshotIDs() -> Set<DocumentID> {
        defer { evicted = [] }
        return evicted
    }

    func document(_ id: DocumentID) -> PersistedDocumentRecord? {
        libraries[id.libraryID]?.documents[id.relativePath]
    }

    private func load(_ db: ReviewDatabase) throws {
        var loaded: [UUID: ReviewLibrary] = [:]
        var events: ArraySlice<ReviewHistoryEvent> = []
        var obsolete: Set<String> = []
        let loadedVersion = try db.transaction {
            try db.validateSchema()
            try db.run("SELECT library, record FROM libraries") { row in
                let record: PersistedLibraryRecord = try db.decoded(row, 1)
                guard record.libraryID.uuidString == row.text(0) else { throw db.corrupt("Library identity mismatch.") }
                loaded[record.libraryID] = ReviewLibrary(record)
            }
            try db.loadDocuments(into: loaded)
            try db.run("SELECT library, operation, summary FROM pending_renames ORDER BY sequence") { row in
                let summary: ReviewReconcileSummary = try db.decoded(row, 2)
                guard let library = loaded[summary.libraryID], row.text(0) == summary.libraryID.uuidString,
                      summary.renameOperationID?.uuidString == row.text(1),
                      summary.publishedPositionPaths?.allSatisfy({ $0.key.libraryID == summary.libraryID && $0.value.libraryID == summary.libraryID }) != false,
                      summary.renamedDocuments.allSatisfy({ $0.from.libraryID == summary.libraryID && $0.to.libraryID == summary.libraryID }),
                      (summary.changedDocuments + summary.addedDocuments + summary.deletedDocuments).allSatisfy({ $0.libraryID == summary.libraryID })
                else { throw db.corrupt("Invalid pending move.") }
                library.pendingRenames.append(summary)
            }
            try db.run("SELECT library, event FROM history ORDER BY sequence") { row in
                let event: ReviewHistoryEvent = try db.decoded(row, 1)
                guard loaded[event.libraryID] != nil, row.text(0) == event.libraryID.uuidString,
                      event.documentID == nil || event.documentID?.libraryID == event.libraryID else {
                    throw db.corrupt("History identity mismatch.")
                }
                events.append(event)
            }
            let overflow = max(0, events.count - policy.maxHistoryEvents)
            if overflow > 0 {
                try trimHistory(overflow, in: db)
                events.removeFirst(overflow)
            }
            try recoverSources(in: db, libraries: loaded, obsolete: &obsolete)
            return try db.dataVersion
        }
        version = loadedVersion
        history = events
        libraries = loaded
        files.remove(obsolete)
    }

    /// Stat referenced files once at open. Verify the digest only when reading the text.
    /// Never sweep files if the database or a reference fails validation.
    private func recoverSources(in db: ReviewDatabase, libraries: [UUID: ReviewLibrary], obsolete: inout Set<String>) throws {
        let folder = try files.open(create: false)
        defer { if let folder { Darwin.close(folder) } }
        var referenced: Set<String> = []
        var repairs: [(PersistedDocumentRecord, String)] = []
        var count = 0
        var bytes = 0
        try db.run("SELECT library, path, file, bytes, captured, digest FROM retained ORDER BY captured, library, path") { row in
            let id = try db.documentID(row)
            let name = row.text(2)
            let size = Int(row.int64(3))
            let digest = row.text(5)
            guard let library = libraries[id.libraryID], var record = library.documents[id.relativePath],
                  let revision = record.lastReadRevision, record.retainedSourceUnavailableReason == nil,
                  let captured = row.date(4), ReviewSnapshotFiles.isSnapshot(name),
                  size >= 0, size <= Int.max - bytes, DocumentRevisionHasher.isValidRevision(digest) else {
                throw db.corrupt("Invalid saved version.")
            }
            referenced.insert(name)
            count += 1
            bytes += size
            if size > self.policy.maxBytesPerDocument {
                record.retainedSourceUnavailableReason = .exceedsPerDocumentLimit(actualBytes: size, limitBytes: self.policy.maxBytesPerDocument)
            } else if let folder,
                      case .regularFile(let stat) = AppStateFileStorage.inspectRegularFile(inDirectoryFD: folder, name: name),
                      stat.size == Int64(size) {
                record.retainedSource = PersistedRetainedSource(revision: revision, fileName: name, byteCount: size,
                                                                capturedAt: captured, digest: digest)
            } else {
                record.retainedSourceUnavailableReason = .missingFromStorage
            }
            if record.retainedSource == nil { repairs.append((record, name)) }
            library.put(record)
        }
        guard try db.totals() == (count, bytes) else { throw db.corrupt("Inconsistent retention counters.") }
        for (record, name) in repairs {
            obsolete.insert(name)
            try db.removeSource(record.id)
            try db.save(record)
        }
        // A lower policy can take effect at reopen. Files referenced before this
        // transaction stay in place until its outcome is known.
        var totals = try db.totals()
        while totals.count > policy.maxSnapshotCount || totals.bytes > policy.maxTotalBytes {
            let id = try db.oldest(excluding: "")
            guard let library = libraries[id.libraryID], var record = library.documents[id.relativePath],
                  let source = record.retainedSource else { throw db.corrupt("Missing saved version.") }
            record.retainedSource = nil
            record.retainedSourceUnavailableReason = .evictedForBudget
            try db.removeSource(id)
            try db.save(record)
            library.put(record)
            obsolete.insert(source.fileName)
            totals.count -= 1
            totals.bytes -= source.byteCount
        }
        if let folder { files.sweep(in: folder, keeping: referenced) }
    }

    private func checkVersion(in db: ReviewDatabase) throws {
        guard try db.dataVersion == version else {
            throw ReviewStoreError.storageIOFailure(operation: "save changes", path: stateFileURL.path,
                                                    underlyingDescription: "The Inbox changed in another window. Try again.")
        }
    }

    func commit(_ updates: ReviewChanges, expiringAt now: Date? = nil) throws {
        let cutoff = now.flatMap { date in policy.maxSnapshotAge.map { date.addingTimeInterval(-$0) } }
        if updates.isEmpty {
            guard let cutoff, let database, try !database.expired(before: cutoff).isEmpty else { return }
        }
        if database == nil { database = try ReviewDatabase.open(at: stateFileURL, create: true) }
        guard let db = database else { throw POSIXError(.ENOENT) }
        var changes = updates
        var obsolete: Set<String> = []
        var staged: String?
        var invalidated: Set<DocumentID> = []
        var historyOverflow = 0
        do {
            try db.transaction {
                // A concurrent first writer may have installed the database since
                // prepare(). Accept only an empty store under the same write lock.
                if version == nil, try db.integer("SELECT EXISTS(SELECT 1 FROM libraries)") == 0 {
                    version = try db.dataVersion
                }
                try checkVersion(in: db)
                if let source = changes.stagedSource {
                    try files.write(source.data, fileName: source.fileName)
                    staged = source.fileName
                    work.snapshotsStaged += 1
                }
                if let library = changes.library {
                    try db.run("""
                    INSERT INTO libraries(library, record) VALUES (?, ?)
                    ON CONFLICT (library) DO UPDATE SET record = excluded.record
                    """, [.text(library.libraryID.uuidString), try db.encoded(library)])
                }
                try writeDocuments(changes, in: db, obsolete: &obsolete, invalidated: &invalidated)
                try enforceRetention(in: db, changes: &changes, cutoff: cutoff, obsolete: &obsolete, invalidated: &invalidated)
                if let removed = changes.dequeue {
                    try db.run("DELETE FROM pending_renames WHERE operation = ? AND library = ?",
                               [.text(removed.operationID.uuidString), .text(removed.libraryID.uuidString)])
                }
                if let summary = changes.enqueue, let operation = summary.renameOperationID {
                    try db.run("INSERT INTO pending_renames (library, operation, summary) VALUES (?, ?, ?)",
                               [.text(summary.libraryID.uuidString), .text(operation.uuidString), try db.encoded(summary)])
                }
                for event in changes.history.suffix(policy.maxHistoryEvents) {
                    try db.run("INSERT INTO history (library, event) VALUES (?, ?)",
                               [.text(event.libraryID.uuidString), try db.encoded(event)])
                    work.historyInserted += 1
                }
                historyOverflow = max(0, history.count + min(changes.history.count, policy.maxHistoryEvents) - policy.maxHistoryEvents)
                if historyOverflow > 0 { try trimHistory(historyOverflow, in: db) }
            }
        } catch {
            version = nil // Recheck the durable outcome before retrying a failed write.
            // Never remove a file that a failed COMMIT may actually have published.
            // If the database itself is unreadable, leave it for recovery on reopen.
            if let staged, (try? db.integer("SELECT EXISTS(SELECT 1 FROM retained WHERE file = ?)", [.text(staged)])) == 0 {
                files.remove([staged])
            }
            throw error
        }
        work.commits += 1
        if let library = changes.library {
            if let existing = libraries[library.libraryID] { existing.record = library }
            else { libraries[library.libraryID] = ReviewLibrary(library) }
        }
        for id in changes.removed { libraries[id.libraryID]?.remove(id.relativePath) }
        for record in changes.documents.values { libraries[record.id.libraryID]?.put(record) }
        if let removed = changes.dequeue {
            libraries[removed.libraryID]?.pendingRenames.removeAll { $0.renameOperationID == removed.operationID }
        }
        if let summary = changes.enqueue { libraries[summary.libraryID]?.pendingRenames.append(summary) }
        if historyOverflow > 0 { history.removeFirst(historyOverflow) }
        history.append(contentsOf: changes.history.suffix(policy.maxHistoryEvents))
        evicted.formUnion(invalidated)
        files.remove(obsolete)
    }

    /// Remove old keys first. A swap, chain or rename onto an existing document
    /// can transfer a retained file to a different key within this same batch.
    private func writeDocuments(
        _ changes: ReviewChanges, in db: ReviewDatabase, obsolete: inout Set<String>, invalidated: inout Set<DocumentID>
    ) throws {
        var toRetain: [DocumentID: PersistedRetainedSource] = [:]
        for removed in changes.removed {
            guard let previous = document(removed) else { continue }
            let id = previous.id
            if let old = previous.retainedSource {
                obsolete.insert(old.fileName)
                invalidated.insert(id)
            }
            try db.run("DELETE FROM documents WHERE library = ? AND path = ?", [.text(id.libraryID.uuidString), .text(id.relativePath)])
            work.documentsWritten += 1
        }
        for record in changes.documents.values {
            let id = record.id
            let old = changes.removed.contains(id) ? nil : document(id)
            // Swift paths compare canonically equivalent spellings as equal. A
            // changed byte spelling must not leave a second binary SQLite key.
            if let old, !old.id.relativePath.utf8.elementsEqual(id.relativePath.utf8) {
                try db.run("DELETE FROM documents WHERE library = ? AND path = ?", [.text(id.libraryID.uuidString), .text(old.id.relativePath)])
                work.documentsWritten += 1
                if let source = old.retainedSource {
                    obsolete.insert(source.fileName)
                    if source.fileName != record.retainedSource?.fileName { invalidated.insert(id) }
                }
                toRetain[id] = record.retainedSource
            } else if old?.retainedSource != record.retainedSource {
                if let source = old?.retainedSource {
                    try db.removeSource(id)
                    obsolete.insert(source.fileName)
                    if source.fileName != record.retainedSource?.fileName { invalidated.insert(id) }
                }
                toRetain[id] = record.retainedSource
            }
            try db.save(record)
            work.documentsWritten += 1
        }
        for (id, source) in toRetain {
            try db.saveSource(source, for: id)
            obsolete.remove(source.fileName)
        }
    }

    private func enforceRetention(
        in db: ReviewDatabase, changes: inout ReviewChanges, cutoff: Date?,
        obsolete: inout Set<String>, invalidated: inout Set<DocumentID>
    ) throws {
        func evict(_ id: DocumentID, reason: RetainedSourceUnavailableReason) throws -> Int {
            guard var record = changes.documents[id] ?? document(id), let source = record.retainedSource else {
                throw db.corrupt("Missing saved version.")
            }
            work.retentionCandidates += 1
            record.retainedSource = nil
            record.retainedSourceUnavailableReason = reason
            changes.documents[id] = record
            try db.removeSource(id)
            try db.save(record)
            work.documentsWritten += 1
            obsolete.insert(source.fileName)
            invalidated.insert(id)
            return source.byteCount
        }
        if let cutoff {
            for id in try db.expired(before: cutoff) { _ = try evict(id, reason: .expired) }
        }
        guard let incoming = changes.stagedSource else { return }
        var totals = try db.totals()
        while totals.count > policy.maxSnapshotCount || totals.bytes > policy.maxTotalBytes {
            let id = try db.oldest(excluding: incoming.fileName)
            totals.bytes -= try evict(id, reason: .evictedForBudget)
            totals.count -= 1
        }
    }

    private func trimHistory(_ count: Int, in db: ReviewDatabase) throws {
        try db.run("DELETE FROM history WHERE sequence IN (SELECT sequence FROM history ORDER BY sequence LIMIT ?)", [.integer(Int64(count))])
        work.historyRemoved += count
    }

    func removeLibraries(_ ids: Set<UUID>) throws {
        guard !ids.isEmpty, let db = database else { return }
        var obsolete: Set<String> = []
        var invalidated: Set<DocumentID> = []
        do {
            try db.transaction {
                try checkVersion(in: db)
                for id in ids {
                    guard let library = libraries[id] else { continue }
                    for path in library.retained {
                        guard let record = library.documents[path], let source = record.retainedSource else { continue }
                        obsolete.insert(source.fileName)
                        invalidated.insert(record.id)
                    }
                    try db.run("DELETE FROM libraries WHERE library = ?", [.text(id.uuidString)])
                }
            }
        } catch {
            version = nil
            throw error
        }
        work.commits += 1
        for id in ids { libraries.removeValue(forKey: id) }
        history.removeAll { ids.contains($0.libraryID) }
        evicted.formUnion(invalidated)
        files.remove(obsolete)
    }
}
