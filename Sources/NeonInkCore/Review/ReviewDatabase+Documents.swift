import Foundation

extension ReviewDatabase {
    /// Ordinary baseline rows consist entirely of SQLite values. Only optional,
    /// structured metadata needs a codec when reopening a library.
    private static let columns = [
        "library", "path", "title", "format", "size", "modified", "device", "inode",
        "presence", "origin", "revision", "previous", "baseline", "generation",
        "read_revision", "read_generation", "read_at", "reviewed_revision", "reviewed_generation", "reviewed_at",
        "submission", "first_seen", "last_seen", "last_changed", "renamed_from", "renamed_at",
        "deleted_at", "excluded_at", "unavailable"
    ]
    private static let selectDocuments = "SELECT \(columns.joined(separator: ", ")) FROM documents"
    private static let upsertDocument = """
    INSERT INTO documents (\(columns.joined(separator: ", ")))
    VALUES (\(columns.map { _ in "?" }.joined(separator: ", ")))
    ON CONFLICT (library, path) DO UPDATE SET
    \(columns.dropFirst(2).map { "\($0) = excluded.\($0)" }.joined(separator: ", "))
    """

    func save(_ record: PersistedDocumentRecord) throws {
        try run(Self.upsertDocument, [
            .text(record.id.libraryID.uuidString), .text(record.id.relativePath), .text(record.title), .text(record.format.rawValue),
            .integer(record.fileSize), .date(record.modifiedAt), .unsigned(record.filesystemIdentity?.systemNumber),
            .unsigned(record.filesystemIdentity?.fileNumber), .text(record.presence.rawValue), .text(record.origin.rawValue),
            .text(record.currentRevision), .string(record.previousRevision), .string(record.baselineRevision), .unsigned(record.revisionGeneration),
            .string(record.lastReadRevision), .unsigned(record.lastReadGeneration), .date(record.lastReadAt),
            .string(record.lastReviewedRevision), .unsigned(record.lastReviewedGeneration), .date(record.lastReviewedAt),
            try encoded(record.submission), .date(record.firstSeenAt), .date(record.lastSeenAt), .date(record.lastChangedAt),
            .string(record.renamedFrom?.relativePath), .date(record.lastRenamedAt), .date(record.deletedAt), .date(record.excludedAt),
            try encoded(record.retainedSourceUnavailableReason)
        ])
    }

    func loadDocuments(into libraries: [UUID: ReviewLibrary]) throws {
        var legacySubmissions: [DocumentID] = []
        try run(Self.selectDocuments) { row in
            let id = try self.documentID(row)
            guard let library = libraries[id.libraryID], library.documents[id.relativePath] == nil,
                  let format = DocumentFormat(rawValue: row.text(3)),
                  let presence = ReviewDocumentPresence(rawValue: row.text(8)),
                  let origin = ReviewDocumentOrigin(rawValue: row.text(9)),
                  let generation = row.unsigned(13),
                  let firstSeen = row.date(21), let lastSeen = row.date(22) else {
                throw self.corrupt("Invalid document record.")
            }
            let identity: FilesystemIdentity?
            if let device = row.unsigned(6), let inode = row.unsigned(7) {
                identity = FilesystemIdentity(systemNumber: device, fileNumber: inode)
            } else {
                identity = nil
            }
            let input = ReviewSnapshotDocument(
                id: id, title: row.text(2), format: format, contentRevision: row.text(10),
                fileSize: row.int64(4), modifiedAt: row.date(5), filesystemIdentity: identity
            )
            var record = PersistedDocumentRecord(input, origin: origin, at: firstSeen)
            record.presence = presence
            record.previousRevision = row.string(11)
            record.baselineRevision = row.string(12)
            record.revisionGeneration = generation
            record.lastReadRevision = row.string(14)
            record.lastReadGeneration = row.unsigned(15)
            record.lastReadAt = row.date(16)
            record.lastReviewedRevision = row.string(17)
            record.lastReviewedGeneration = row.unsigned(18)
            record.lastReviewedAt = row.date(19)
            if !row.isNull(20) { record.submission = try self.decoded(row, 20, as: PersistedSubmission.self) }
            record.lastSeenAt = lastSeen
            record.lastChangedAt = row.date(23)
            record.renamedFrom = row.string(24).map { DocumentID(libraryID: id.libraryID, relativePath: $0) }
            record.lastRenamedAt = row.date(25)
            record.deletedAt = row.date(26)
            record.excludedAt = row.date(27)
            if !row.isNull(28) { record.retainedSourceUnavailableReason = try self.decoded(row, 28, as: RetainedSourceUnavailableReason.self) }
            guard row.isNull(6) == row.isNull(7), row.int64(4) >= 0,
                  row.isNull(14) == row.isNull(15), row.isNull(15) == row.isNull(16),
                  row.isNull(17) == row.isNull(18), row.isNull(18) == row.isNull(19),
                  (record.lastReadGeneration ?? 0) <= generation, (record.lastReviewedGeneration ?? 0) <= generation,
                  (record.submission?.generation ?? 0) <= generation else {
                throw self.corrupt("Invalid reading or review receipt.")
            }
            if record.hasSubmission, record.submission?.id == nil {
                record.submission?.id = UUID()
                legacySubmissions.append(id)
            }
            library.put(record)
        }
        // Finish the cursor before writing. The load transaction holds the
        // write lock so concurrent stores see the same IDs, even after a swap.
        for id in legacySubmissions {
            guard let submission = libraries[id.libraryID]?.documents[id.relativePath]?.submission else {
                throw corrupt("Missing review submission.")
            }
            try run("UPDATE documents SET submission = ? WHERE library = ? AND path = ?",
                    [try encoded(submission), .text(id.libraryID.uuidString), .text(id.relativePath)])
        }
    }

    func documentID(_ row: Row) throws -> DocumentID {
        guard let id = UUID(uuidString: row.text(0)) else { throw corrupt("Invalid library identifier.") }
        return DocumentID(libraryID: id, relativePath: row.text(1))
    }

    func removeSource(_ id: DocumentID) throws {
        try run("DELETE FROM retained WHERE library = ? AND path = ?", [.text(id.libraryID.uuidString), .text(id.relativePath)])
    }

    func saveSource(_ source: PersistedRetainedSource, for id: DocumentID) throws {
        try run("INSERT INTO retained (library, path, file, bytes, captured, digest) VALUES (?, ?, ?, ?, ?, ?)", [
            .text(id.libraryID.uuidString), .text(id.relativePath), .text(source.fileName),
            .integer(Int64(source.byteCount)), .date(source.capturedAt), .text(source.digest)
        ])
    }

    func totals() throws -> (count: Int, bytes: Int) {
        var totals: (Int, Int)?
        try run("SELECT count, bytes FROM retention WHERE id = 1") { totals = (Int($0.int64(0)), Int($0.int64(1))) }
        guard let totals else { throw corrupt("Missing retention counters.") }
        return totals
    }

    func expired(before cutoff: Date) throws -> [DocumentID] {
        var ids: [DocumentID] = []
        try run("SELECT library, path FROM retained INDEXED BY oldest_snapshot WHERE captured < ?", [.date(cutoff)]) {
            try ids.append(self.documentID($0))
        }
        return ids
    }

    func oldest(excluding file: String) throws -> DocumentID {
        var oldest: DocumentID?
        try run("""
        SELECT library, path FROM retained INDEXED BY oldest_snapshot
        WHERE file != ? ORDER BY captured, library, path LIMIT 1
        """, [.text(file)]) { oldest = try self.documentID($0) }
        guard let oldest else { throw corrupt("Inconsistent retention counters.") }
        return oldest
    }
}
