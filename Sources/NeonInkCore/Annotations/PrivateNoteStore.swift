import Foundation

private struct PersistedPrivateNotesFile: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var notes: [PrivateNote]

    init(
        schemaVersion: Int = PersistedPrivateNotesFile.currentSchemaVersion,
        notes: [PrivateNote] = []
    ) {
        self.schemaVersion = schemaVersion
        self.notes = notes
    }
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

    /// Returns all persisted private notes, optionally scoped to `libraryID`.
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
            var notes = try loadNotes()
            guard notes.count < maxTotalNotes else {
                throw AnnotationStoreError.capacityExceeded(limit: maxTotalNotes)
            }

            let documentCount = notes.reduce(into: 0) { count, existing in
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
            notes.append(note)
            try saveNotes(notes)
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
            var notes = try loadNotes()
            guard let index = notes.firstIndex(where: { $0.id == noteID && $0.documentID == documentID }) else {
                throw AnnotationStoreError.noteNotFound(noteID)
            }

            notes[index].body = validatedBody
            notes[index].updatedAt = updatedAt
            let updated = notes[index]
            try saveNotes(notes)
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
            var notes = try loadNotes()
            guard let index = notes.firstIndex(where: { $0.id == noteID && $0.documentID == documentID }) else {
                throw AnnotationStoreError.noteNotFound(noteID)
            }

            notes[index].anchor = anchor
            notes[index].updatedAt = updatedAt
            let updated = notes[index]
            try saveNotes(notes)
            return updated
        }
    }

    /// Deletes a single private note owned by `documentID`.
    public func deleteNote(documentID: DocumentID, noteID: UUID) throws {
        try AnnotationValidation.validateDocumentID(documentID)

        try storage.withWriteLock {
            var notes = try loadNotes()
            guard let index = notes.firstIndex(where: { $0.id == noteID && $0.documentID == documentID }) else {
                throw AnnotationStoreError.noteNotFound(noteID)
            }

            notes.remove(at: index)
            try saveNotes(notes)
        }
    }

    /// Deletes all private notes attached to `documentID` and returns the number removed.
    @discardableResult
    public func deleteNotes(for documentID: DocumentID) throws -> Int {
        try AnnotationValidation.validateDocumentID(documentID)
        guard try storageFileExists() else {
            return 0
        }

        return try storage.withWriteLock {
            var notes = try loadNotes()
            let beforeCount = notes.count
            notes.removeAll { $0.documentID == documentID }
            let removedCount = beforeCount - notes.count
            if removedCount > 0 {
                try saveNotes(notes)
            }
            return removedCount
        }
    }

    /// Moves all private notes from `oldDocumentID` to `newDocumentID` within the same library.
    @discardableResult
    public func renameDocument(
        from oldDocumentID: DocumentID,
        to newDocumentID: DocumentID
    ) throws -> Int {
        try AnnotationValidation.validateDocumentID(oldDocumentID)
        try AnnotationValidation.validateDocumentID(newDocumentID)
        guard oldDocumentID.libraryID == newDocumentID.libraryID else {
            throw AnnotationStoreError.invalidDocumentRename
        }

        guard try storageFileExists() else {
            return 0
        }

        if oldDocumentID == newDocumentID {
            _ = try loadNotes()
            return 0
        }

        return try storage.withWriteLock {
            var notes = try loadNotes()
            var movingCount = 0
            var existingTargetCount = 0
            for note in notes {
                if note.documentID == oldDocumentID {
                    movingCount += 1
                } else if note.documentID == newDocumentID {
                    existingTargetCount += 1
                }
            }

            guard movingCount > 0 else {
                return 0
            }
            guard existingTargetCount + movingCount <= maxNotesPerDocument else {
                throw AnnotationStoreError.capacityExceeded(limit: maxNotesPerDocument)
            }

            for index in notes.indices where notes[index].documentID == oldDocumentID {
                notes[index].documentID = newDocumentID
            }
            try saveNotes(notes)
            return movingCount
        }
    }

    /// Atomically applies a batch of document deletions and within-library renames (including
    /// swaps, chains, and overwritten destinations) under a single write lock and atomic write.
    @discardableResult
    public func applyReconciliation(
        deletes: Set<DocumentID> = [],
        renames: [DocumentID: DocumentID] = [:]
    ) throws -> AnnotationReconciliationResult {
        let plan = try ValidatedAnnotationReconciliation.validate(deletes: deletes, renames: renames)
        guard !plan.isEmpty else {
            return .empty
        }
        guard try storageFileExists() else {
            return .empty
        }

        return try storage.withWriteLock {
            let notes = try loadNotes()
            let (updatedNotes, result) = plan.apply(to: notes, documentID: \.documentID)
            if result.didMutate {
                try saveNotes(updatedNotes)
            }
            return result
        }
    }

    /// Removes all private notes belonging to `libraryID` without accessing any library folder.
    @discardableResult
    public func purgeLibrary(_ libraryID: UUID) throws -> Int {
        guard try storageFileExists() else {
            return 0
        }

        return try storage.withWriteLock {
            var notes = try loadNotes()
            let beforeCount = notes.count
            notes.removeAll { $0.documentID.libraryID == libraryID }
            let removedCount = beforeCount - notes.count
            if removedCount > 0 {
                try saveNotes(notes)
            }
            return removedCount
        }
    }

    /// Explicitly resets private note storage to an empty valid file for corruption recovery.
    public func resetStorage() throws {
        try storage.withWriteLock {
            try saveNotes([])
        }
    }

    // MARK: - Persistence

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

    private func loadNotes() throws -> [PrivateNote] {
        try loadSnapshot().records
    }

    private func loadSnapshot() throws -> AnnotationReadSnapshot<PrivateNote> {
        let data: Data?
        do {
            data = try storage.readDataIfExists()
        } catch {
            readCache.clear()
            throw error
        }

        guard let data else {
            readCache.clear()
            return .empty
        }

        if let cached = readCache.snapshot(matching: data) {
            return cached
        }

        readCache.clear()
        readCache.recordDecode()

        let notes = try decodeAndValidateNotes(from: data)
        if data.count <= readCache.maxCachedBytes {
            let snapshot = AnnotationReadSnapshot(
                records: notes,
                documentID: \.documentID,
                sortForDisplay: Self.sortForDisplay
            )
            readCache.store(rawData: data, snapshot: snapshot)
            return snapshot
        }

        return AnnotationReadSnapshot(uncachedRecords: notes)
    }

    private func decodeAndValidateNotes(from data: Data) throws -> [PrivateNote] {
        try AnnotationFileStorage.validateSchemaHeader(
            data: data,
            expectedVersion: PersistedPrivateNotesFile.currentSchemaVersion,
            collectionKey: "notes"
        )

        let decoded: PersistedPrivateNotesFile
        do {
            decoded = try AnnotationFileStorage.makeDecoder().decode(PersistedPrivateNotesFile.self, from: data)
        } catch {
            throw AnnotationStoreError.corruptedStorage
        }

        guard decoded.schemaVersion == PersistedPrivateNotesFile.currentSchemaVersion,
              decoded.notes.count <= maxTotalNotes else {
            throw AnnotationStoreError.corruptedStorage
        }

        var seenIDs = Set<UUID>()
        seenIDs.reserveCapacity(decoded.notes.count)
        var countsByDocument: [DocumentID: Int] = [:]

        for note in decoded.notes {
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

            let nextCount = (countsByDocument[note.documentID] ?? 0) + 1
            guard nextCount <= maxNotesPerDocument else {
                throw AnnotationStoreError.corruptedStorage
            }
            countsByDocument[note.documentID] = nextCount
        }

        return decoded.notes
    }

    private func saveNotes(_ notes: [PrivateNote]) throws {
        let sorted = Self.sortForStorage(notes)
        let payload = PersistedPrivateNotesFile(
            schemaVersion: PersistedPrivateNotesFile.currentSchemaVersion,
            notes: sorted
        )

        let data: Data
        do {
            data = try AnnotationFileStorage.makeEncoder().encode(payload)
        } catch {
            throw AnnotationStoreError.persistenceFailed
        }

        do {
            try storage.writeDataAtomically(data)
        } catch {
            readCache.clear()
            throw error
        }

        if data.count <= readCache.maxCachedBytes {
            let snapshot = AnnotationReadSnapshot(
                records: sorted,
                documentID: \.documentID,
                sortForDisplay: Self.sortForDisplay
            )
            readCache.store(rawData: data, snapshot: snapshot)
        } else {
            readCache.clear()
        }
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
}
