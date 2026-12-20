import Foundation

private struct PersistedPrivateNotesFile: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var notes: [PrivateNote]
    var tombstones: [PersistedAnnotationTombstone<PrivateNote>]?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        notes = try container.decode([PrivateNote].self, forKey: .notes)
        // Older files omit this key. An explicit null indicates malformed storage.
        tombstones = container.contains(.tombstones)
            ? try container.decode([PersistedAnnotationTombstone<PrivateNote>].self, forKey: .tombstones)
            : nil
    }

    init(
        schemaVersion: Int = PersistedPrivateNotesFile.currentSchemaVersion,
        notes: [PrivateNote] = [],
        tombstones: [PersistedAnnotationTombstone<PrivateNote>] = []
    ) {
        self.schemaVersion = schemaVersion
        self.notes = notes
        self.tombstones = tombstones.isEmpty ? nil : tombstones
    }
}

private struct PrivateNotesPayload: Sendable {
    var notes: [PrivateNote]
    var tombstones: [PersistedAnnotationTombstone<PrivateNote>]
}

/// Durable, actor-isolated store for human-only private notes and highlights.
///
/// Stores data exclusively at `<stateDir>/Annotations/Private/notes.json`, strictly outside
/// user library folders and physically separate from `SharedCommentStore`.
public actor PrivateNoteStore {
    public nonisolated let stateURL: URL
    public nonisolated let storageFileURL: URL

    private let storage: AnnotationFileStorage
    private let maxNotesPerDocument: Int
    private let maxTotalNotes: Int
    private var readCache: AnnotationReadCache<PrivateNote>

    public init(stateURL: URL) {
        self.init(
            stateURL: stateURL,
            maxNotesPerDocument: AnnotationLimits.maxNotesPerDocument,
            maxTotalNotes: AnnotationLimits.maxTotalNotes
        )
    }

    init(
        stateURL: URL,
        maxNotesPerDocument: Int,
        maxTotalNotes: Int,
        maxCachedBytes: Int = AnnotationReadCache<PrivateNote>.defaultMaxCachedBytes
    ) {
        let storage = AnnotationFileStorage(
            stateURL: stateURL,
            subdirectoryName: "Private",
            fileName: "notes.json"
        )
        self.stateURL = storage.stateURL
        self.storageFileURL = storage.fileURL
        self.storage = storage
        self.maxNotesPerDocument = max(1, maxNotesPerDocument)
        self.maxTotalNotes = max(1, maxTotalNotes)
        self.readCache = AnnotationReadCache(maxCachedBytes: maxCachedBytes)
    }

    var debugDecodeCount: Int {
        readCache.decodeCount
    }

    var debugCachedByteCount: Int {
        readCache.cachedByteCount
    }

    // MARK: - Queries

    /// Returns all private notes anchored to `documentID`, ordered by creation time.
    public func notes(for documentID: DocumentID) throws -> [PrivateNote] {
        try AnnotationValidation.validateDocumentID(documentID)
        let snapshot = try loadSnapshot()
        return snapshot.records(
            for: documentID,
            documentID: \.documentID,
            sortForDisplay: Self.sortForDisplay
        )
    }

    /// Returns a specific private note only if it belongs to `documentID`.
    public func note(documentID: DocumentID, noteID: UUID) throws -> PrivateNote? {
        try AnnotationValidation.validateDocumentID(documentID)
        let snapshot = try loadSnapshot()
        return snapshot.record(for: documentID, documentID: \.documentID) { $0.id == noteID }
    }

    /// Returns all active persisted private notes, optionally scoped to `libraryID`.
    public func allNotes(in libraryID: UUID? = nil) throws -> [PrivateNote] {
        let persisted = try loadSnapshot().records
        let filtered: [PrivateNote]
        if let libraryID {
            filtered = persisted.filter { $0.documentID.libraryID == libraryID }
        } else {
            filtered = persisted
        }
        return Self.sortForDisplay(filtered)
    }

    /// Returns `true` when this store contains any active or tombstoned private notes for `libraryID`.
    ///
    /// Fails closed (throwing `AnnotationStoreError`) if persisted storage is unreadable or invalid,
    /// and returns `false` without creating files when no storage file exists yet.
    public func hasRecords(forLibrary libraryID: UUID) throws -> Bool {
        let snapshot = try loadSnapshot()
        return snapshot.hasRecords(forLibrary: libraryID, documentID: \.documentID)
    }

    /// Synchronously inspects persisted private-note storage for any active or tombstoned records
    /// belonging to `libraryID` using this store's own schema validation.
    ///
    /// Fails closed (throwing `AnnotationStoreError`) if persisted storage is unreadable or invalid,
    /// and returns `false` without creating files when no storage file exists yet.
    public nonisolated func hasRecords(forLibraryID libraryID: UUID) throws -> Bool {
        guard let data = try storage.readDataIfExists() else {
            return false
        }
        let decoded = try Self.decodeAndValidatePayload(
            from: data,
            maxNotesPerDocument: maxNotesPerDocument,
            maxTotalNotes: maxTotalNotes
        )
        return decoded.notes.contains(where: { $0.documentID.libraryID == libraryID })
            || decoded.tombstones.contains(where: { $0.record.documentID.libraryID == libraryID })
    }

    // MARK: - Mutations

    /// Creates a human private note or highlight-only annotation (empty `body`) on `documentID`.
    @discardableResult
    public func createNote(
        documentID: DocumentID,
        anchor: TextQuoteAnchor,
        body: String = "",
        createdAt: Date = Date()
    ) throws -> PrivateNote {
        try AnnotationValidation.validateDocumentID(documentID)
        try AnnotationValidation.validateAnchor(anchor)
        let validatedBody = try AnnotationValidation.validateBody(body, allowEmpty: true)

        return try storage.withWriteLock {
            var payload = try loadPayload()
            guard payload.notes.count + payload.tombstones.count < maxTotalNotes else {
                throw AnnotationStoreError.capacityExceeded(limit: maxTotalNotes)
            }

            let documentCount = payload.notes.reduce(into: 0) { count, existing in
                if existing.documentID == documentID {
                    count += 1
                }
            }
            guard documentCount < maxNotesPerDocument else {
                throw AnnotationStoreError.capacityExceeded(limit: maxNotesPerDocument)
            }

            let note = PrivateNote(
                documentID: documentID,
                anchor: anchor,
                body: validatedBody,
                createdAt: createdAt,
                updatedAt: createdAt
            )
            payload.notes.append(note)
            try savePayload(notes: payload.notes, tombstones: payload.tombstones)
            return note
        }
    }

    /// Updates the text of an existing private note owned by `documentID`.
    /// Passing an empty or whitespace-only `body` converts the note into a highlight-only entry.
    @discardableResult
    public func updateNote(
        documentID: DocumentID,
        noteID: UUID,
        body: String,
        updatedAt: Date = Date()
    ) throws -> PrivateNote {
        try AnnotationValidation.validateDocumentID(documentID)
        let validatedBody = try AnnotationValidation.validateBody(body, allowEmpty: true)

        return try storage.withWriteLock {
            var payload = try loadPayload()
            guard let index = payload.notes.firstIndex(where: { $0.id == noteID && $0.documentID == documentID }) else {
                throw AnnotationStoreError.noteNotFound(noteID)
            }

            payload.notes[index].body = validatedBody
            payload.notes[index].updatedAt = updatedAt
            let updated = payload.notes[index]
            try savePayload(notes: payload.notes, tombstones: payload.tombstones)
            return updated
        }
    }

    /// Reattaches a fresh passage anchor to an existing private note owned by `documentID`.
    @discardableResult
    public func reattachAnchor(
        documentID: DocumentID,
        noteID: UUID,
        anchor: TextQuoteAnchor,
        updatedAt: Date = Date()
    ) throws -> PrivateNote {
        try AnnotationValidation.validateDocumentID(documentID)
        try AnnotationValidation.validateAnchor(anchor)

        return try storage.withWriteLock {
            var payload = try loadPayload()
            guard let index = payload.notes.firstIndex(where: { $0.id == noteID && $0.documentID == documentID }) else {
                throw AnnotationStoreError.noteNotFound(noteID)
            }

            payload.notes[index].anchor = anchor
            payload.notes[index].updatedAt = updatedAt
            let updated = payload.notes[index]
            try savePayload(notes: payload.notes, tombstones: payload.tombstones)
            return updated
        }
    }

    /// Deletes a single private note owned by `documentID`.
    public func deleteNote(documentID: DocumentID, noteID: UUID) throws {
        try AnnotationValidation.validateDocumentID(documentID)

        try storage.withWriteLock {
            var payload = try loadPayload()
            guard let index = payload.notes.firstIndex(where: { $0.id == noteID && $0.documentID == documentID }) else {
                throw AnnotationStoreError.noteNotFound(noteID)
            }

            payload.notes.remove(at: index)
            try savePayload(notes: payload.notes, tombstones: payload.tombstones)
        }
    }

    /// Explicitly deletes all active and tombstoned private notes attached to `documentID`
    /// and returns the number removed.
    @discardableResult
    public func deleteNotes(for documentID: DocumentID) throws -> Int {
        try AnnotationValidation.validateDocumentID(documentID)
        guard try storageFileExists() else {
            return 0
        }

        return try storage.withWriteLock {
            var payload = try loadPayload()
            let beforeCount = payload.notes.count + payload.tombstones.count
            payload.notes.removeAll { $0.documentID == documentID }
            payload.tombstones.removeAll { $0.record.documentID == documentID }
            let removedCount = beforeCount - (payload.notes.count + payload.tombstones.count)
            if removedCount > 0 {
                try savePayload(notes: payload.notes, tombstones: payload.tombstones)
            }
            return removedCount
        }
    }

    /// Applies the same overwrite semantics as a single filesystem rename in a batch.
    @discardableResult
    public func renameDocument(from oldDocumentID: DocumentID, to newDocumentID: DocumentID) throws -> Int {
        try AnnotationValidation.validateDocumentID(oldDocumentID)
        try AnnotationValidation.validateDocumentID(newDocumentID)
        return try applyReconciliation(renames: [oldDocumentID: newDocumentID]).renamedCount
    }

    /// Atomically applies a batch of document deletions, temporary-deletion tombstones,
    /// exact-revision tombstone restorations, and within-library renames (including swaps,
    /// chains, and overwritten destinations) under a single write lock and atomic write.
    ///
    /// Unsupported filesystem paths (such as valid POSIX paths with backslashes, CR/LF, or
    /// lengths above `AnnotationLimits.maxRelativePathCharacters`) do not abort unrelated valid
    /// changes in the batch; structurally malformed paths and invalid renames still fail closed.
    @discardableResult
    public func applyReconciliation(
        deletes: Set<DocumentID> = [],
        tombstones: [DocumentID: String] = [:],
        restores: [DocumentID: String] = [:],
        recreated: Set<DocumentID> = [],
        renames: [DocumentID: DocumentID] = [:]
    ) throws -> AnnotationReconciliationResult {
        let plan = try ValidatedAnnotationReconciliation.validate(
            deletes: deletes,
            tombstones: tombstones,
            restores: restores,
            recreated: recreated,
            renames: renames
        )
        guard !plan.isEmpty else {
            return .empty
        }
        guard try storageFileExists() else {
            return .empty
        }
        if plan.isRestoreOnly {
            let snapshot = try loadSnapshot()
            guard !snapshot.tombstones.isEmpty else {
                return .empty
            }
        }

        return try storage.withWriteLock {
            let payload = try loadPayload()
            let (updatedNotes, updatedTombstones, result) = try plan.apply(
                activeRecords: payload.notes,
                existingTombstones: payload.tombstones,
                documentID: \.documentID,
                anchoredRevision: \.anchor.anchoredRevision,
                maxPerDocument: maxNotesPerDocument
            )
            if result.didMutate {
                try savePayload(notes: updatedNotes, tombstones: updatedTombstones)
            }
            return result
        }
    }

    /// Explicitly removes all active and tombstoned private notes belonging to `libraryID`
    /// without accessing any library folder.
    @discardableResult
    public func purgeLibrary(_ libraryID: UUID) throws -> Int {
        guard try storageFileExists() else {
            return 0
        }

        return try storage.withWriteLock {
            var payload = try loadPayload()
            let beforeCount = payload.notes.count + payload.tombstones.count
            payload.notes.removeAll { $0.documentID.libraryID == libraryID }
            payload.tombstones.removeAll { $0.record.documentID.libraryID == libraryID }
            let removedCount = beforeCount - (payload.notes.count + payload.tombstones.count)
            if removedCount > 0 {
                try savePayload(notes: payload.notes, tombstones: payload.tombstones)
            }
            return removedCount
        }
    }

    /// Explicitly removes all active and tombstoned private notes whose library ID is not in
    /// `keepIDs` under a single write lock and atomic write.
    @discardableResult
    public func pruneLibraries(keeping keepIDs: Set<UUID>) throws -> Int {
        guard try storageFileExists() else {
            return 0
        }

        return try storage.withWriteLock {
            var payload = try loadPayload()
            let beforeCount = payload.notes.count + payload.tombstones.count
            payload.notes.removeAll { !keepIDs.contains($0.documentID.libraryID) }
            payload.tombstones.removeAll { !keepIDs.contains($0.record.documentID.libraryID) }
            let removedCount = beforeCount - (payload.notes.count + payload.tombstones.count)
            if removedCount > 0 {
                try savePayload(notes: payload.notes, tombstones: payload.tombstones)
            }
            return removedCount
        }
    }

    /// Explicitly resets private note storage to an empty valid file for corruption recovery.
    public func resetStorage() throws {
        try storage.withWriteLock {
            try savePayload(notes: [], tombstones: [], resetting: true)
        }
    }

    // MARK: - Persistence

    public var hasRegularStorageFile: Bool {
        (try? storage.fileExists()) == true
    }

    /// Recheck corruption and the file type when the user requests a Finder reveal.
    public func corruptedFileForFinder() -> URL? {
        storage.corruptedFileForFinder { _ = try loadSnapshot() }
    }

    private func storageFileExists() throws -> Bool {
        do {
            let exists = try storage.fileExists()
            if !exists {
                readCache.clear()
            }
            return exists
        } catch {
            readCache.clear()
            throw error
        }
    }

    private func loadPayload() throws -> PrivateNotesPayload {
        let snapshot = try loadSnapshot()
        return PrivateNotesPayload(notes: snapshot.records, tombstones: snapshot.tombstones)
    }

    private func loadSnapshot() throws -> AnnotationReadSnapshot<PrivateNote> {
        try readCache.load(from: storage, documentID: \.documentID, sortForDisplay: Self.sortForDisplay) { data in
            let payload = try Self.decodeAndValidatePayload(
                from: data,
                maxNotesPerDocument: maxNotesPerDocument,
                maxTotalNotes: maxTotalNotes
            )
            return (payload.notes, payload.tombstones)
        }
    }

    private static func decodeAndValidatePayload(
        from data: Data,
        maxNotesPerDocument: Int,
        maxTotalNotes: Int
    ) throws -> PrivateNotesPayload {
        let decoded: PersistedPrivateNotesFile
        do {
            decoded = try AnnotationFileStorage.makeDecoder().decode(PersistedPrivateNotesFile.self, from: data)
        } catch {
            throw AnnotationStoreError.corruptedStorage
        }

        let tombstones = decoded.tombstones ?? []
        guard decoded.schemaVersion == PersistedPrivateNotesFile.currentSchemaVersion,
              decoded.notes.count + tombstones.count <= maxTotalNotes else {
            throw AnnotationStoreError.corruptedStorage
        }

        var seenIDs = Set<UUID>()
        seenIDs.reserveCapacity(decoded.notes.count + tombstones.count)
        var countsByDocument: [DocumentID: Int] = [:]

        for note in decoded.notes {
            try validatePersistedNote(note, seenIDs: &seenIDs)

            let nextCount = (countsByDocument[note.documentID] ?? 0) + 1
            guard nextCount <= maxNotesPerDocument else {
                throw AnnotationStoreError.corruptedStorage
            }
            countsByDocument[note.documentID] = nextCount
        }

        var tombstoneCounts: [AnnotationTombstoneBucketKey: Int] = [:]
        for tombstone in tombstones {
            do {
                try AnnotationValidation.validateRevision(tombstone.deletedRevision)
            } catch {
                throw AnnotationStoreError.corruptedStorage
            }
            try validatePersistedNote(tombstone.record, seenIDs: &seenIDs)

            let bucketKey = AnnotationTombstoneBucketKey(
                documentID: tombstone.record.documentID,
                deletedRevision: tombstone.deletedRevision
            )
            let nextCount = (tombstoneCounts[bucketKey] ?? 0) + 1
            guard nextCount <= maxNotesPerDocument else {
                throw AnnotationStoreError.corruptedStorage
            }
            tombstoneCounts[bucketKey] = nextCount
        }

        return PrivateNotesPayload(notes: decoded.notes, tombstones: tombstones)
    }

    private static func validatePersistedNote(
        _ note: PrivateNote,
        seenIDs: inout Set<UUID>
    ) throws {
        guard seenIDs.insert(note.id).inserted else {
            throw AnnotationStoreError.corruptedStorage
        }
        do {
            try AnnotationValidation.validateDocumentID(note.documentID)
            try AnnotationValidation.validateAnchor(note.anchor)
        } catch {
            throw AnnotationStoreError.corruptedStorage
        }
        guard AnnotationValidation.validatePersistedBody(note.body, allowEmpty: true) else {
            throw AnnotationStoreError.corruptedStorage
        }
    }

    private func savePayload(
        notes: [PrivateNote],
        tombstones: [PersistedAnnotationTombstone<PrivateNote>],
        resetting: Bool = false
    ) throws {
        let sorted = Self.sortForStorage(notes)
        let sortedTombstones = Self.sortTombstonesForStorage(tombstones)
        let payload = PersistedPrivateNotesFile(
            schemaVersion: PersistedPrivateNotesFile.currentSchemaVersion,
            notes: sorted,
            tombstones: sortedTombstones
        )

        try readCache.save(
            payload, to: storage, resetting: resetting, records: sorted, tombstones: sortedTombstones,
            documentID: \.documentID, sortForDisplay: Self.sortForDisplay
        )
    }

    private static func sortForDisplay(_ notes: [PrivateNote]) -> [PrivateNote] {
        notes.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private static func sortForStorage(_ notes: [PrivateNote]) -> [PrivateNote] {
        notes.sorted { lhs, rhs in
            if lhs.documentID.libraryID.uuidString != rhs.documentID.libraryID.uuidString {
                return lhs.documentID.libraryID.uuidString < rhs.documentID.libraryID.uuidString
            }
            if lhs.documentID.relativePath != rhs.documentID.relativePath {
                return lhs.documentID.relativePath < rhs.documentID.relativePath
            }
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private static func sortTombstonesForStorage(
        _ tombstones: [PersistedAnnotationTombstone<PrivateNote>]
    ) -> [PersistedAnnotationTombstone<PrivateNote>] {
        tombstones.sorted { lhs, rhs in
            if lhs.record.documentID.libraryID.uuidString != rhs.record.documentID.libraryID.uuidString {
                return lhs.record.documentID.libraryID.uuidString < rhs.record.documentID.libraryID.uuidString
            }
            if lhs.record.documentID.relativePath != rhs.record.documentID.relativePath {
                return lhs.record.documentID.relativePath < rhs.record.documentID.relativePath
            }
            if lhs.deletedRevision != rhs.deletedRevision {
                return lhs.deletedRevision < rhs.deletedRevision
            }
            if lhs.record.createdAt != rhs.record.createdAt {
                return lhs.record.createdAt < rhs.record.createdAt
            }
            return lhs.record.id.uuidString < rhs.record.id.uuidString
        }
    }
}
