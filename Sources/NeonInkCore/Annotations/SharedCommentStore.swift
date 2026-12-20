import Foundation

private struct PersistedSharedCommentsFile: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var threads: [SharedCommentThread]

    init(
        schemaVersion: Int = PersistedSharedCommentsFile.currentSchemaVersion,
        threads: [SharedCommentThread] = []
    ) {
        self.schemaVersion = schemaVersion
        self.threads = threads
    }
}

/// Durable, actor-isolated store for explicitly shared review comment threads.
///
/// Stores data exclusively at `<stateDir>/Annotations/Shared/threads.json`, strictly outside
/// user library folders and physically separate from `PrivateNoteStore`.
public actor SharedCommentStore {
    public nonisolated let stateURL: URL
    public nonisolated let storageFileURL: URL
    nonisolated let lockFileURL: URL

    private let storage: AnnotationFileStorage
    private let maxThreadsPerDocument: Int
    private let maxMessagesPerThread: Int
    private let maxTotalThreads: Int
    private var readCache: AnnotationReadCache<SharedCommentThread>

    public init(stateURL: URL) {
        self.init(
            stateURL: stateURL,
            maxThreadsPerDocument: AnnotationLimits.maxThreadsPerDocument,
            maxMessagesPerThread: AnnotationLimits.maxMessagesPerThread,
            maxTotalThreads: AnnotationLimits.maxTotalThreads
        )
    }

    init(
        stateURL: URL,
        maxThreadsPerDocument: Int,
        maxMessagesPerThread: Int,
        maxTotalThreads: Int,
        maxCachedBytes: Int = AnnotationReadCache<SharedCommentThread>.defaultMaxCachedBytes
    ) {
        let storage = AnnotationFileStorage(
            stateURL: stateURL,
            subdirectoryName: "Shared",
            fileName: "threads.json"
        )
        self.stateURL = storage.stateURL
        self.storageFileURL = storage.fileURL
        self.lockFileURL = storage.lockFileURL
        self.storage = storage
        self.maxThreadsPerDocument = max(1, maxThreadsPerDocument)
        self.maxMessagesPerThread = max(1, maxMessagesPerThread)
        self.maxTotalThreads = max(1, maxTotalThreads)
        self.readCache = AnnotationReadCache(maxCachedBytes: maxCachedBytes)
    }

    var debugDecodeCount: Int {
        readCache.decodeCount
    }

    var debugCachedByteCount: Int {
        readCache.cachedByteCount
    }

    // MARK: - Queries

    /// Returns all shared comment threads anchored to `documentID`, ordered by creation time.
    public func threads(for documentID: DocumentID) throws -> [SharedCommentThread] {
        try AnnotationValidation.validateDocumentID(documentID)
        let snapshot = try loadSnapshot()
        return snapshot.records(
            for: documentID,
            documentID: \.documentID,
            sortForDisplay: Self.sortForDisplay
        )
    }

    /// Returns a specific shared comment thread only if it belongs to `documentID`.
    public func thread(documentID: DocumentID, threadID: UUID) throws -> SharedCommentThread? {
        try AnnotationValidation.validateDocumentID(documentID)
        let snapshot = try loadSnapshot()
        return snapshot.record(for: documentID, documentID: \.documentID) { $0.id == threadID }
    }

    /// Returns all persisted shared comment threads, optionally scoped to `libraryID`.
    public func allThreads(in libraryID: UUID? = nil) throws -> [SharedCommentThread] {
        let persisted = try loadSnapshot().records
        let filtered: [SharedCommentThread]
        if let libraryID {
            filtered = persisted.filter { $0.documentID.libraryID == libraryID }
        } else {
            filtered = persisted
        }
        return Self.sortForDisplay(filtered)
    }

    // MARK: - Mutations

    /// Starts a new shared comment thread authored by `.human` on `documentID`.
    @discardableResult
    public func startThread(
        documentID: DocumentID,
        anchor: TextQuoteAnchor,
        body: String,
        createdAt: Date = Date()
    ) throws -> SharedCommentThread {
        try AnnotationValidation.validateDocumentID(documentID)
        try AnnotationValidation.validateAnchor(anchor)
        let validatedBody = try AnnotationValidation.validateBody(body, allowEmpty: false)

        return try storage.withWriteLock {
            var threads = try loadThreads()
            guard threads.count < maxTotalThreads else {
                throw AnnotationStoreError.capacityExceeded(limit: maxTotalThreads)
            }

            let documentCount = threads.reduce(into: 0) { count, existing in
                if existing.documentID == documentID {
                    count += 1
                }
            }
            guard documentCount < maxThreadsPerDocument else {
                throw AnnotationStoreError.capacityExceeded(limit: maxThreadsPerDocument)
            }

            let initialMessage = SharedCommentMessage(
                body: validatedBody,
                author: .human,
                createdAt: createdAt
            )
            let thread = SharedCommentThread(
                documentID: documentID,
                anchor: anchor,
                messages: [initialMessage],
                createdAt: createdAt,
                updatedAt: createdAt,
                isResolved: false,
                resolvedAt: nil
            )
            threads.append(thread)
            try saveThreads(threads)
            return thread
        }
    }

    /// Appends a reply from `.human` or `.agent` to an existing thread owned by `documentID`.
    ///
    /// Preserves the thread's resolution state so replying never overrides human resolution decisions.
    @discardableResult
    public func reply(
        documentID: DocumentID,
        threadID: UUID,
        body: String,
        author: SharedCommentAuthor
    ) throws -> SharedCommentThread {
        try reply(
            documentID: documentID,
            threadID: threadID,
            body: body,
            author: author,
            createdAt: Date()
        )
    }

    /// Appends a reply with an explicit timestamp to an existing thread owned by `documentID`.
    ///
    /// Preserves the thread's resolution state so replying never overrides human resolution decisions.
    @discardableResult
    public func reply(
        documentID: DocumentID,
        threadID: UUID,
        body: String,
        author: SharedCommentAuthor,
        createdAt: Date
    ) throws -> SharedCommentThread {
        try reply(
            documentID: documentID,
            threadID: threadID,
            body: body,
            author: author,
            createdAt: createdAt,
            beforePersist: {}
        )
    }

    /// Appends a reply to an existing thread owned by `documentID`, invoking `beforePersist`
    /// inside the exclusive write lock immediately before atomic persistence.
    ///
    /// If `beforePersist` throws, the reply is aborted with no new message persisted.
    /// Preserves the thread's resolution state so replying never overrides human resolution decisions.
    @discardableResult
    public func reply(
        documentID: DocumentID,
        threadID: UUID,
        body: String,
        author: SharedCommentAuthor,
        createdAt: Date = Date(),
        beforePersist: @Sendable () throws -> Void
    ) throws -> SharedCommentThread {
        try AnnotationValidation.validateDocumentID(documentID)
        let validatedBody = try AnnotationValidation.validateBody(body, allowEmpty: false)

        return try storage.withWriteLock {
            var threads = try loadThreads()
            guard let index = threads.firstIndex(where: { $0.id == threadID && $0.documentID == documentID }) else {
                throw AnnotationStoreError.threadNotFound(threadID)
            }

            guard threads[index].messages.count < maxMessagesPerThread else {
                throw AnnotationStoreError.capacityExceeded(limit: maxMessagesPerThread)
            }

            let message = SharedCommentMessage(
                body: validatedBody,
                author: author,
                createdAt: createdAt
            )
            threads[index].messages.append(message)
            threads[index].updatedAt = createdAt
            let updated = threads[index]
            try beforePersist()
            try saveThreads(threads)
            return updated
        }
    }

    /// Marks an existing thread owned by `documentID` as resolved.
    @discardableResult
    public func resolveThread(
        documentID: DocumentID,
        threadID: UUID,
        resolvedAt: Date = Date()
    ) throws -> SharedCommentThread {
        try AnnotationValidation.validateDocumentID(documentID)

        return try storage.withWriteLock {
            var threads = try loadThreads()
            guard let index = threads.firstIndex(where: { $0.id == threadID && $0.documentID == documentID }) else {
                throw AnnotationStoreError.threadNotFound(threadID)
            }

            if !threads[index].isResolved {
                threads[index].isResolved = true
                threads[index].resolvedAt = resolvedAt
                threads[index].updatedAt = resolvedAt
                try saveThreads(threads)
            }
            return threads[index]
        }
    }

    /// Reopens a resolved thread owned by `documentID`.
    @discardableResult
    public func reopenThread(
        documentID: DocumentID,
        threadID: UUID,
        updatedAt: Date = Date()
    ) throws -> SharedCommentThread {
        try AnnotationValidation.validateDocumentID(documentID)

        return try storage.withWriteLock {
            var threads = try loadThreads()
            guard let index = threads.firstIndex(where: { $0.id == threadID && $0.documentID == documentID }) else {
                throw AnnotationStoreError.threadNotFound(threadID)
            }

            if threads[index].isResolved || threads[index].resolvedAt != nil {
                threads[index].isResolved = false
                threads[index].resolvedAt = nil
                threads[index].updatedAt = updatedAt
                try saveThreads(threads)
            }
            return threads[index]
        }
    }

    /// Reattaches a fresh passage anchor to an existing thread owned by `documentID`.
    @discardableResult
    public func reattachAnchor(
        documentID: DocumentID,
        threadID: UUID,
        anchor: TextQuoteAnchor,
        updatedAt: Date = Date()
    ) throws -> SharedCommentThread {
        try AnnotationValidation.validateDocumentID(documentID)
        try AnnotationValidation.validateAnchor(anchor)

        return try storage.withWriteLock {
            var threads = try loadThreads()
            guard let index = threads.firstIndex(where: { $0.id == threadID && $0.documentID == documentID }) else {
                throw AnnotationStoreError.threadNotFound(threadID)
            }

            threads[index].anchor = anchor
            threads[index].updatedAt = updatedAt
            let updated = threads[index]
            try saveThreads(threads)
            return updated
        }
    }

    /// Deletes a single shared comment thread owned by `documentID`.
    public func deleteThread(documentID: DocumentID, threadID: UUID) throws {
        try AnnotationValidation.validateDocumentID(documentID)

        try storage.withWriteLock {
            var threads = try loadThreads()
            guard let index = threads.firstIndex(where: { $0.id == threadID && $0.documentID == documentID }) else {
                throw AnnotationStoreError.threadNotFound(threadID)
            }

            threads.remove(at: index)
            try saveThreads(threads)
        }
    }

    /// Deletes all shared comment threads attached to `documentID` and returns the number removed.
    @discardableResult
    public func deleteThreads(for documentID: DocumentID) throws -> Int {
        try AnnotationValidation.validateDocumentID(documentID)
        guard try storageFileExists() else {
            return 0
        }

        return try storage.withWriteLock {
            var threads = try loadThreads()
            let beforeCount = threads.count
            threads.removeAll { $0.documentID == documentID }
            let removedCount = beforeCount - threads.count
            if removedCount > 0 {
                try saveThreads(threads)
            }
            return removedCount
        }
    }

    /// Moves all shared comment threads from `oldDocumentID` to `newDocumentID` within the same library.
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
            _ = try loadThreads()
            return 0
        }

        return try storage.withWriteLock {
            var threads = try loadThreads()
            var movingCount = 0
            var existingTargetCount = 0
            for thread in threads {
                if thread.documentID == oldDocumentID {
                    movingCount += 1
                } else if thread.documentID == newDocumentID {
                    existingTargetCount += 1
                }
            }

            guard movingCount > 0 else {
                return 0
            }
            guard existingTargetCount + movingCount <= maxThreadsPerDocument else {
                throw AnnotationStoreError.capacityExceeded(limit: maxThreadsPerDocument)
            }

            for index in threads.indices where threads[index].documentID == oldDocumentID {
                threads[index].documentID = newDocumentID
            }
            try saveThreads(threads)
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
            let threads = try loadThreads()
            let (updatedThreads, result) = plan.apply(to: threads, documentID: \.documentID)
            if result.didMutate {
                try saveThreads(updatedThreads)
            }
            return result
        }
    }

    /// Removes all shared comment threads belonging to `libraryID` without accessing any library folder.
    @discardableResult
    public func purgeLibrary(_ libraryID: UUID) throws -> Int {
        guard try storageFileExists() else {
            return 0
        }

        return try storage.withWriteLock {
            var threads = try loadThreads()
            let beforeCount = threads.count
            threads.removeAll { $0.documentID.libraryID == libraryID }
            let removedCount = beforeCount - threads.count
            if removedCount > 0 {
                try saveThreads(threads)
            }
            return removedCount
        }
    }

    /// Explicitly resets shared comment storage to an empty valid file for corruption recovery.
    public func resetStorage() throws {
        try storage.withWriteLock {
            try saveThreads([])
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

    private func loadThreads() throws -> [SharedCommentThread] {
        try loadSnapshot().records
    }

    private func loadSnapshot() throws -> AnnotationReadSnapshot<SharedCommentThread> {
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

        let threads = try decodeAndValidateThreads(from: data)
        if data.count <= readCache.maxCachedBytes {
            let snapshot = AnnotationReadSnapshot(
                records: threads,
                documentID: \.documentID,
                sortForDisplay: Self.sortForDisplay
            )
            readCache.store(rawData: data, snapshot: snapshot)
            return snapshot
        }

        return AnnotationReadSnapshot(uncachedRecords: threads)
    }

    private func decodeAndValidateThreads(from data: Data) throws -> [SharedCommentThread] {
        try AnnotationFileStorage.validateSchemaHeader(
            data: data,
            expectedVersion: PersistedSharedCommentsFile.currentSchemaVersion,
            collectionKey: "threads"
        )

        let decoded: PersistedSharedCommentsFile
        do {
            decoded = try AnnotationFileStorage.makeDecoder().decode(PersistedSharedCommentsFile.self, from: data)
        } catch {
            throw AnnotationStoreError.corruptedStorage
        }

        guard decoded.schemaVersion == PersistedSharedCommentsFile.currentSchemaVersion,
              decoded.threads.count <= maxTotalThreads else {
            throw AnnotationStoreError.corruptedStorage
        }

        var seenThreadIDs = Set<UUID>()
        seenThreadIDs.reserveCapacity(decoded.threads.count)
        var seenMessageIDs = Set<UUID>()
        var countsByDocument: [DocumentID: Int] = [:]

        for thread in decoded.threads {
            guard seenThreadIDs.insert(thread.id).inserted else {
                throw AnnotationStoreError.corruptedStorage
            }
            do {
                try AnnotationValidation.validateDocumentID(thread.documentID)
                try AnnotationValidation.validateAnchor(thread.anchor)
            } catch {
                throw AnnotationStoreError.corruptedStorage
            }
            guard !thread.messages.isEmpty,
                  thread.messages.count <= maxMessagesPerThread else {
                throw AnnotationStoreError.corruptedStorage
            }
            if !thread.isResolved && thread.resolvedAt != nil {
                throw AnnotationStoreError.corruptedStorage
            }

            for message in thread.messages {
                guard seenMessageIDs.insert(message.id).inserted,
                      AnnotationValidation.validatePersistedBody(message.body, allowEmpty: false) else {
                    throw AnnotationStoreError.corruptedStorage
                }
            }

            let nextCount = (countsByDocument[thread.documentID] ?? 0) + 1
            guard nextCount <= maxThreadsPerDocument else {
                throw AnnotationStoreError.corruptedStorage
            }
            countsByDocument[thread.documentID] = nextCount
        }

        return decoded.threads
    }

    private func saveThreads(_ threads: [SharedCommentThread]) throws {
        let sorted = Self.sortForStorage(threads)
        let payload = PersistedSharedCommentsFile(
            schemaVersion: PersistedSharedCommentsFile.currentSchemaVersion,
            threads: sorted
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

    private static func sortForDisplay(_ threads: [SharedCommentThread]) -> [SharedCommentThread] {
        threads.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private static func sortForStorage(_ threads: [SharedCommentThread]) -> [SharedCommentThread] {
        threads.sorted { lhs, rhs in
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
