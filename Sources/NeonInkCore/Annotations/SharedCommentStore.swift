import Foundation

private struct PersistedSharedCommentsFile: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var threads: [SharedCommentThread]
    var tombstones: [PersistedAnnotationTombstone<SharedCommentThread>]?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        threads = try container.decode([SharedCommentThread].self, forKey: .threads)
        // Older files omit this key. An explicit null indicates malformed storage.
        tombstones = container.contains(.tombstones)
            ? try container.decode([PersistedAnnotationTombstone<SharedCommentThread>].self, forKey: .tombstones)
            : nil
    }

    init(
        schemaVersion: Int = PersistedSharedCommentsFile.currentSchemaVersion,
        threads: [SharedCommentThread] = [],
        tombstones: [PersistedAnnotationTombstone<SharedCommentThread>] = []
    ) {
        self.schemaVersion = schemaVersion
        self.threads = threads
        self.tombstones = tombstones.isEmpty ? nil : tombstones
    }
}

private struct SharedCommentsPayload: Sendable {
    var threads: [SharedCommentThread]
    var tombstones: [PersistedAnnotationTombstone<SharedCommentThread>]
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

    /// Returns all active persisted shared comment threads, optionally scoped to `libraryID`.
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

    /// Returns `true` when this store contains any active or tombstoned shared comment threads
    /// for `libraryID`.
    ///
    /// Fails closed (throwing `AnnotationStoreError`) if persisted storage is unreadable or invalid,
    /// and returns `false` without creating files when no storage file exists yet.
    public func hasRecords(forLibrary libraryID: UUID) throws -> Bool {
        let snapshot = try loadSnapshot()
        return snapshot.hasRecords(forLibrary: libraryID, documentID: \.documentID)
    }

    /// Synchronously inspects persisted shared-comment storage for any active or tombstoned records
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
            maxThreadsPerDocument: maxThreadsPerDocument,
            maxMessagesPerThread: maxMessagesPerThread,
            maxTotalThreads: maxTotalThreads
        )
        return decoded.threads.contains(where: { $0.documentID.libraryID == libraryID })
            || decoded.tombstones.contains(where: { $0.record.documentID.libraryID == libraryID })
    }

    /// Mirrors restore-only reconciliation without exposing archived messages to the reader.
    public func hasRecoverableThreads(for documentID: DocumentID, revision: String) throws -> Bool {
        try AnnotationValidation.validateDocumentID(documentID)
        guard !revision.isEmpty, revision != DocumentRevisionHasher.emptyContentRevision else { return false }
        let snapshot = try loadSnapshot()
        guard snapshot.tombstones.contains(where: {
            $0.record.documentID == documentID && $0.deletedRevision == revision
        }) else { return false }
        return snapshot.record(for: documentID, documentID: \.documentID, where: { _ in true }) == nil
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
            var payload = try loadPayload()
            guard payload.threads.count + payload.tombstones.count < maxTotalThreads else {
                throw AnnotationStoreError.capacityExceeded(limit: maxTotalThreads)
            }

            let documentCount = payload.threads.reduce(into: 0) { count, existing in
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
            payload.threads.append(thread)
            try savePayload(threads: payload.threads, tombstones: payload.tombstones)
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
            var payload = try loadPayload()
            guard let index = payload.threads.firstIndex(where: { $0.id == threadID && $0.documentID == documentID }) else {
                throw AnnotationStoreError.threadNotFound(threadID)
            }

            guard payload.threads[index].messages.count < maxMessagesPerThread else {
                throw AnnotationStoreError.capacityExceeded(limit: maxMessagesPerThread)
            }

            let message = SharedCommentMessage(
                body: validatedBody,
                author: author,
                createdAt: createdAt
            )
            payload.threads[index].messages.append(message)
            payload.threads[index].updatedAt = createdAt
            let updated = payload.threads[index]
            try beforePersist()
            try savePayload(threads: payload.threads, tombstones: payload.tombstones)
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
            var payload = try loadPayload()
            guard let index = payload.threads.firstIndex(where: { $0.id == threadID && $0.documentID == documentID }) else {
                throw AnnotationStoreError.threadNotFound(threadID)
            }

            if !payload.threads[index].isResolved {
                payload.threads[index].isResolved = true
                payload.threads[index].resolvedAt = resolvedAt
                payload.threads[index].updatedAt = resolvedAt
                try savePayload(threads: payload.threads, tombstones: payload.tombstones)
            }
            return payload.threads[index]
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
            var payload = try loadPayload()
            guard let index = payload.threads.firstIndex(where: { $0.id == threadID && $0.documentID == documentID }) else {
                throw AnnotationStoreError.threadNotFound(threadID)
            }

            if payload.threads[index].isResolved || payload.threads[index].resolvedAt != nil {
                payload.threads[index].isResolved = false
                payload.threads[index].resolvedAt = nil
                payload.threads[index].updatedAt = updatedAt
                try savePayload(threads: payload.threads, tombstones: payload.tombstones)
            }
            return payload.threads[index]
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
            var payload = try loadPayload()
            guard let index = payload.threads.firstIndex(where: { $0.id == threadID && $0.documentID == documentID }) else {
                throw AnnotationStoreError.threadNotFound(threadID)
            }

            payload.threads[index].anchor = anchor
            payload.threads[index].updatedAt = updatedAt
            let updated = payload.threads[index]
            try savePayload(threads: payload.threads, tombstones: payload.tombstones)
            return updated
        }
    }

    /// Deletes a single shared comment thread owned by `documentID`.
    public func deleteThread(documentID: DocumentID, threadID: UUID) throws {
        try AnnotationValidation.validateDocumentID(documentID)

        try storage.withWriteLock {
            var payload = try loadPayload()
            guard let index = payload.threads.firstIndex(where: { $0.id == threadID && $0.documentID == documentID }) else {
                throw AnnotationStoreError.threadNotFound(threadID)
            }

            payload.threads.remove(at: index)
            try savePayload(threads: payload.threads, tombstones: payload.tombstones)
        }
    }

    /// Explicitly deletes all active and tombstoned shared comment threads attached to `documentID`
    /// and returns the number removed.
    @discardableResult
    public func deleteThreads(for documentID: DocumentID) throws -> Int {
        try AnnotationValidation.validateDocumentID(documentID)
        guard try storageFileExists() else {
            return 0
        }

        return try storage.withWriteLock {
            var payload = try loadPayload()
            let beforeCount = payload.threads.count + payload.tombstones.count
            payload.threads.removeAll { $0.documentID == documentID }
            payload.tombstones.removeAll { $0.record.documentID == documentID }
            let removedCount = beforeCount - (payload.threads.count + payload.tombstones.count)
            if removedCount > 0 {
                try savePayload(threads: payload.threads, tombstones: payload.tombstones)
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
    /// Tombstoned threads remain durably stored for exact-revision restoration while stay hidden
    /// from active reads and MCP queries (`threads(for:)` / `reply(...)`).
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
        renames: [DocumentID: DocumentID] = [:],
        beforePersist: @Sendable () throws -> Void = {}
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
            let (updatedThreads, updatedTombstones, result) = try plan.apply(
                activeRecords: payload.threads,
                existingTombstones: payload.tombstones,
                documentID: \.documentID,
                anchoredRevision: \.anchor.anchoredRevision,
                maxPerDocument: maxThreadsPerDocument
            )
            if result.didMutate {
                try beforePersist()
                try savePayload(threads: updatedThreads, tombstones: updatedTombstones)
            }
            return result
        }
    }

    /// Explicitly removes all active and tombstoned shared comment threads belonging to
    /// `libraryID` without accessing any library folder.
    @discardableResult
    public func purgeLibrary(_ libraryID: UUID) throws -> Int {
        guard try storageFileExists() else {
            return 0
        }

        return try storage.withWriteLock {
            var payload = try loadPayload()
            let beforeCount = payload.threads.count + payload.tombstones.count
            payload.threads.removeAll { $0.documentID.libraryID == libraryID }
            payload.tombstones.removeAll { $0.record.documentID.libraryID == libraryID }
            let removedCount = beforeCount - (payload.threads.count + payload.tombstones.count)
            if removedCount > 0 {
                try savePayload(threads: payload.threads, tombstones: payload.tombstones)
            }
            return removedCount
        }
    }

    /// Explicitly removes all active and tombstoned shared comment threads whose library ID is
    /// not in `keepIDs` under a single write lock and atomic write.
    @discardableResult
    public func pruneLibraries(keeping keepIDs: Set<UUID>) throws -> Int {
        guard try storageFileExists() else {
            return 0
        }

        return try storage.withWriteLock {
            var payload = try loadPayload()
            let beforeCount = payload.threads.count + payload.tombstones.count
            payload.threads.removeAll { !keepIDs.contains($0.documentID.libraryID) }
            payload.tombstones.removeAll { !keepIDs.contains($0.record.documentID.libraryID) }
            let removedCount = beforeCount - (payload.threads.count + payload.tombstones.count)
            if removedCount > 0 {
                try savePayload(threads: payload.threads, tombstones: payload.tombstones)
            }
            return removedCount
        }
    }

    /// Explicitly resets shared comment storage to an empty valid file for corruption recovery.
    public func resetStorage() throws {
        try storage.withWriteLock {
            try savePayload(threads: [], tombstones: [], resetting: true)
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

    private func loadPayload() throws -> SharedCommentsPayload {
        let snapshot = try loadSnapshot()
        return SharedCommentsPayload(threads: snapshot.records, tombstones: snapshot.tombstones)
    }

    private func loadSnapshot() throws -> AnnotationReadSnapshot<SharedCommentThread> {
        try readCache.load(from: storage, documentID: \.documentID, sortForDisplay: Self.sortForDisplay) { data in
            let payload = try Self.decodeAndValidatePayload(
                from: data,
                maxThreadsPerDocument: maxThreadsPerDocument,
                maxMessagesPerThread: maxMessagesPerThread,
                maxTotalThreads: maxTotalThreads
            )
            return (payload.threads, payload.tombstones)
        }
    }

    private static func decodeAndValidatePayload(
        from data: Data,
        maxThreadsPerDocument: Int,
        maxMessagesPerThread: Int,
        maxTotalThreads: Int
    ) throws -> SharedCommentsPayload {
        let decoded: PersistedSharedCommentsFile
        do {
            decoded = try AnnotationFileStorage.makeDecoder().decode(PersistedSharedCommentsFile.self, from: data)
        } catch {
            throw AnnotationStoreError.corruptedStorage
        }

        let tombstones = decoded.tombstones ?? []
        guard decoded.schemaVersion == PersistedSharedCommentsFile.currentSchemaVersion,
              decoded.threads.count + tombstones.count <= maxTotalThreads else {
            throw AnnotationStoreError.corruptedStorage
        }

        var seenThreadIDs = Set<UUID>()
        seenThreadIDs.reserveCapacity(decoded.threads.count + tombstones.count)
        var seenMessageIDs = Set<UUID>()
        var countsByDocument: [DocumentID: Int] = [:]

        for thread in decoded.threads {
            try validatePersistedThread(
                thread,
                maxMessagesPerThread: maxMessagesPerThread,
                seenThreadIDs: &seenThreadIDs,
                seenMessageIDs: &seenMessageIDs
            )

            let nextCount = (countsByDocument[thread.documentID] ?? 0) + 1
            guard nextCount <= maxThreadsPerDocument else {
                throw AnnotationStoreError.corruptedStorage
            }
            countsByDocument[thread.documentID] = nextCount
        }

        var tombstoneCounts: [AnnotationTombstoneBucketKey: Int] = [:]
        for tombstone in tombstones {
            do {
                try AnnotationValidation.validateRevision(tombstone.deletedRevision)
            } catch {
                throw AnnotationStoreError.corruptedStorage
            }
            try validatePersistedThread(
                tombstone.record,
                maxMessagesPerThread: maxMessagesPerThread,
                seenThreadIDs: &seenThreadIDs,
                seenMessageIDs: &seenMessageIDs
            )

            let bucketKey = AnnotationTombstoneBucketKey(
                documentID: tombstone.record.documentID,
                deletedRevision: tombstone.deletedRevision
            )
            let nextCount = (tombstoneCounts[bucketKey] ?? 0) + 1
            guard nextCount <= maxThreadsPerDocument else {
                throw AnnotationStoreError.corruptedStorage
            }
            tombstoneCounts[bucketKey] = nextCount
        }

        return SharedCommentsPayload(threads: decoded.threads, tombstones: tombstones)
    }

    private static func validatePersistedThread(
        _ thread: SharedCommentThread,
        maxMessagesPerThread: Int,
        seenThreadIDs: inout Set<UUID>,
        seenMessageIDs: inout Set<UUID>
    ) throws {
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
    }

    private func savePayload(
        threads: [SharedCommentThread],
        tombstones: [PersistedAnnotationTombstone<SharedCommentThread>],
        resetting: Bool = false
    ) throws {
        let sorted = Self.sortForStorage(threads)
        let sortedTombstones = Self.sortTombstonesForStorage(tombstones)
        let payload = PersistedSharedCommentsFile(
            schemaVersion: PersistedSharedCommentsFile.currentSchemaVersion,
            threads: sorted,
            tombstones: sortedTombstones
        )

        try readCache.save(
            payload, to: storage, resetting: resetting, records: sorted, tombstones: sortedTombstones,
            documentID: \.documentID, sortForDisplay: Self.sortForDisplay
        )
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

    private static func sortTombstonesForStorage(
        _ tombstones: [PersistedAnnotationTombstone<SharedCommentThread>]
    ) -> [PersistedAnnotationTombstone<SharedCommentThread>] {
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
