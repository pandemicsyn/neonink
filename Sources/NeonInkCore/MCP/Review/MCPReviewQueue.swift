import Darwin
import Foundation
import os

/// Durable, idempotent queue for MCP review requests with direct in-process wake.
///
/// Derives all storage strictly outside user libraries and outside the disposable search index,
/// co-located beside the app state file (`stateURL`):
/// `<stateDir>/MCP/ReviewQueue/{pending,acknowledged,queue.lock}`.
///
/// Copies of a `MCPReviewQueue` value share the same in-process wake channel so an embedded MCP
/// tool handler wakes the owning app directly on `submit(...)` without kernel directory watchers
/// or distributed notifications, while durable files on disk preserve pending requests across
/// crashes, restarts, and catch-up scans.
public struct MCPReviewQueue: Sendable {
    /// Maximum number of durable deduplication receipts retained in `acknowledged/`.
    public static let defaultMaxAcknowledgedReceipts = 10_000

    /// MCP paths default to 1 KiB and submission fields total under 2 KiB.
    /// Leave ample room for JSON escaping, longer paths and legacy records.
    static let maxRecordBytes = 1024 * 1024

    private final class WakeStreams: Sendable {
        private let continuations = OSAllocatedUnfairLock<[UUID: AsyncStream<Void>.Continuation]>(initialState: [:])

        deinit {
            let active = continuations.withLock { dict -> [AsyncStream<Void>.Continuation] in
                let values = Array(dict.values)
                dict.removeAll()
                return values
            }
            for continuation in active {
                continuation.finish()
            }
        }

        func insert(_ continuation: AsyncStream<Void>.Continuation, for id: UUID) {
            continuations.withLock { $0[id] = continuation }
        }

        func remove(id: UUID) {
            _ = continuations.withLock { $0.removeValue(forKey: id) }
        }

        func yieldAll() {
            let active = continuations.withLock { Array($0.values) }
            for continuation in active {
                continuation.yield(())
            }
        }

        var count: Int {
            continuations.withLock { $0.count }
        }
    }

    public let stateURL: URL
    public let queueDirectoryURL: URL
    public let pendingDirectoryURL: URL
    public let acknowledgedDirectoryURL: URL
    let lockFileURL: URL
    let maxAcknowledgedReceipts: Int
    private let wakeStreams: WakeStreams
    private let syncFile: @Sendable (Int32) -> Int32?

    public init(stateURL: URL) {
        self.init(stateURL: stateURL, maxAcknowledgedReceipts: Self.defaultMaxAcknowledgedReceipts)
    }

    init(
        stateURL: URL,
        maxAcknowledgedReceipts: Int,
        syncFile: @escaping @Sendable (Int32) -> Int32? = { AppStateFileStorage.syncDescriptor($0, fullSync: false) }
    ) {
        self.syncFile = syncFile
        let standardizedStateURL = stateURL.standardizedFileURL
        let queueDir = standardizedStateURL
            .deletingLastPathComponent()
            .appendingPathComponent("MCP", isDirectory: true)
            .appendingPathComponent("ReviewQueue", isDirectory: true)
            .standardizedFileURL

        self.stateURL = standardizedStateURL
        self.queueDirectoryURL = queueDir
        self.pendingDirectoryURL = queueDir.appendingPathComponent("pending", isDirectory: true)
        self.acknowledgedDirectoryURL = queueDir.appendingPathComponent("acknowledged", isDirectory: true)
        self.lockFileURL = queueDir.appendingPathComponent("queue.lock", isDirectory: false)
        self.maxAcknowledgedReceipts = max(1, maxAcknowledgedReceipts)
        self.wakeStreams = WakeStreams()
    }

    /// Returns a bounded (`bufferingNewest(1)`) in-process wake stream that yields whenever a new
    /// review request is durably submitted through this shared queue instance.
    public func wakeStream() -> AsyncStream<Void> {
        let streamID = UUID()
        let streams = wakeStreams
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            streams.insert(continuation, for: streamID)
            continuation.onTermination = { [weak streams] _ in
                streams?.remove(id: streamID)
            }
        }
    }

    var wakeSubscriberCountForTesting: Int {
        wakeStreams.count
    }

    package struct VerifiedSubmissionResult: Equatable, Sendable {
        package let created: Bool
        package let canonicalPath: String
        package let format: DocumentFormat
        package let revision: String
    }

    // MARK: - Submission (MCP Server -> Durable Queue)

    /// Verifies on a single pinned file descriptor under the exclusive queue lock that the live
    /// document at `path` matches `expectedRevision`, captures its canonical path and data-only
    /// file generation from that same descriptor, and durably enqueues or enriches the request.
    ///
    /// Throws `MCPReadError.staleRevision` if the on-disk bytes no longer match `expectedRevision`,
    /// never writing a mismatched generation or replacing a pending request for another revision.
    @discardableResult
    package func submitVerified(
        library: LibraryRecord,
        path: String,
        expectedRevision: String,
        requestedAt: Date = Date(),
        metadata: ReviewSubmissionMetadata? = nil,
        isAutomatic: Bool = false,
        reauthorize: () throws -> LibraryRecord
    ) throws -> VerifiedSubmissionResult {
        try submitVerified(
            library: library,
            path: path,
            expectedRevision: expectedRevision,
            requestedAt: requestedAt,
            metadata: metadata,
            isAutomatic: isAutomatic,
            hooks: PinnedFileAccess.TestHooks(),
            reauthorize: reauthorize
        )
    }

    @discardableResult
    func submitVerified(
        library: LibraryRecord,
        path: String,
        expectedRevision: String,
        requestedAt: Date = Date(),
        metadata: ReviewSubmissionMetadata? = nil,
        isAutomatic: Bool = false,
        hooks: PinnedFileAccess.TestHooks,
        reauthorize: () throws -> LibraryRecord
    ) throws -> VerifiedSubmissionResult {
        _ = try PinnedFileAccess.validateDocumentPath(path, exclusions: library.exclusions)
        let validatedRevision = try Self.validateRevision(expectedRevision)
        let normalizedMetadata = metadata.flatMap { $0.isEmpty ? nil : $0 }

        let result = try withExclusiveLock { () throws -> VerifiedSubmissionResult in
            let activeLibrary = try reauthorize()
            let pinnedRoot = try PinnedFileAccess.openPinnedRoot(
                for: activeLibrary, expectedRootIdentity: activeLibrary.rootIdentity, hooks: hooks
            )
            defer { pinnedRoot.close() }

            let inspected = try PinnedFileAccess.inspectFileUnderPinnedRoot(
                pinnedRoot: pinnedRoot,
                library: activeLibrary,
                path: path,
                hooks: hooks
            )

            // Re-verify authorization after hashing so revoked grants or tightened exclusions
            // never leak a current revision in conflicts or persist a queued submission.
            let confirmedLibrary = try reauthorize()
            guard confirmedLibrary.rootPath == activeLibrary.rootPath,
                  confirmedLibrary.exclusions == activeLibrary.exclusions else {
                throw MCPAccessError.accessDenied
            }

            guard inspected.revision == validatedRevision else {
                throw MCPReadError.staleRevision(
                    expectedRevision: validatedRevision,
                    actualRevision: inspected.revision
                )
            }

            let validatedCanonicalPath = try Self.validateRelativePath(
                inspected.canonicalPath,
                exclusions: confirmedLibrary.exclusions
            )
            let inserted = try enqueueLocked(
                libraryID: confirmedLibrary.id,
                validatedPath: validatedCanonicalPath,
                validatedRevision: validatedRevision,
                requestedAt: requestedAt,
                normalizedMetadata: normalizedMetadata,
                isAutomatic: isAutomatic,
                inspected: inspected
            )
            return VerifiedSubmissionResult(
                created: inserted,
                canonicalPath: validatedCanonicalPath,
                format: inspected.format,
                revision: validatedRevision
            )
        }

        if result.created {
            wakeStreams.yieldAll()
        }
        return result
    }

    /// Durably records a review request for `(library.id, path, revision)`.
    ///
    /// Returns `true` when a new request was queued or an existing pending/acknowledged request was
    /// enriched (for example, an explicit `request_review` following an automatic write or adding
    /// richer metadata), or `false` when an identical or richer request for the same
    /// `(library.id, path, revision)` is already pending or has already been processed.
    /// Never writes inside `library.rootURL` and never includes private root paths in errors.
    @discardableResult
    public func submit(library: LibraryRecord, path: String, revision: String) throws -> Bool {
        try submit(library: library, path: path, revision: revision, requestedAt: Date())
    }

    @discardableResult
    public func submit(
        library: LibraryRecord,
        path: String,
        revision: String,
        requestedAt: Date,
        metadata: ReviewSubmissionMetadata? = nil,
        isAutomatic: Bool = false,
        reauthorize: () throws -> Void = {}
    ) throws -> Bool {
        let validatedPath = try Self.validateRelativePath(path, exclusions: library.exclusions)
        let validatedRevision = try Self.validateRevision(revision)
        let normalizedMetadata = metadata.flatMap { $0.isEmpty ? nil : $0 }

        let inserted = try withExclusiveLock {
            try reauthorize()
            let inspected = Self.inspectIfMatching(
                for: validatedPath,
                expectedRevision: validatedRevision,
                in: library
            )
            return try enqueueLocked(
                libraryID: library.id,
                validatedPath: validatedPath,
                validatedRevision: validatedRevision,
                requestedAt: requestedAt,
                normalizedMetadata: normalizedMetadata,
                isAutomatic: isAutomatic,
                inspected: inspected
            )
        }

        if inserted {
            wakeStreams.yieldAll()
        }
        return inserted
    }

    private func enqueueLocked(
        libraryID: UUID,
        validatedPath: String,
        validatedRevision: String,
        requestedAt: Date,
        normalizedMetadata: ReviewSubmissionMetadata?,
        isAutomatic: Bool,
        inspected: PinnedFileAccess.FileRevisionIdentity?
    ) throws -> Bool {
        // Never replace a verified request or receipt when the counter is temporarily unavailable.
        guard inspected?.counterUnavailable != true else {
            throw DocumentReadError.unreadableDocument(path: validatedPath)
        }
        let fileGeneration = inspected?.fileGeneration
        let requestID = MCPReviewRequest.makeRequestID(
            libraryID: libraryID,
            path: validatedPath,
            revision: validatedRevision
        )
        let pendingURL = requestFileURL(in: pendingDirectoryURL, requestID: requestID)

        func makeAttempt(
            requestedAt attemptRequestedAt: Date = requestedAt,
            metadata attemptMetadata: ReviewSubmissionMetadata? = normalizedMetadata,
            isAutomatic attemptIsAutomatic: Bool = isAutomatic,
            fileGeneration attemptFileGeneration: String? = fileGeneration,
            fileIdentity: String? = inspected?.fileIdentity
        ) -> MCPReviewRequest {
            MCPReviewRequest(
                id: requestID,
                libraryID: libraryID,
                path: validatedPath,
                revision: validatedRevision,
                requestedAt: attemptRequestedAt,
                metadata: attemptMetadata,
                isAutomatic: attemptIsAutomatic,
                attemptID: UUID().uuidString.lowercased(),
                fileGeneration: attemptFileGeneration,
                fileIdentity: fileIdentity
            )
        }

        let existingReceipt = try readReceipt(requestID: requestID)
        if let existingPending = try readPending(at: pendingURL) {
            if Self.isDifferentPendingGeneration(
                existing: existingPending.fileGeneration,
                incoming: fileGeneration
            ) {
                if let inspected, Self.validateGeneration(existingPending, inspected: inspected) == .libraryUnavailable {
                    throw DocumentReadError.unreadableDocument(path: validatedPath)
                }
                // A proven new on-disk file generation replaces the stale pending entry cleanly
                // without mixing metadata or automatic/explicit state across generations.
                try writeJSONAtomically(makeAttempt(), to: pendingURL)
                return true
            }

            let effectiveFileGeneration = fileGeneration ?? existingPending.fileGeneration
            let sameGenReceipt: PersistedMCPReviewReceipt? = existingReceipt.flatMap { receipt in
                Self.isDifferentReceiptGeneration(
                    existing: receipt.fileGeneration,
                    incoming: effectiveFileGeneration
                ) ? nil : receipt
            }

            let mergedIsAutomatic = existingPending.isAutomatic && isAutomatic
            let mergedMetadata = Self.mergePendingMetadata(
                existingPending: existingPending,
                existingReceipt: sameGenReceipt,
                incoming: normalizedMetadata,
                incomingIsAutomatic: isAutomatic
            )

            let didEnrich = mergedIsAutomatic != existingPending.isAutomatic
                || mergedMetadata != existingPending.metadata
            guard didEnrich else {
                return false
            }

            let updatedRequest = makeAttempt(
                requestedAt: max(existingPending.requestedAt, requestedAt),
                metadata: mergedMetadata,
                isAutomatic: mergedIsAutomatic,
                fileGeneration: effectiveFileGeneration,
                fileIdentity: inspected?.fileIdentity ?? existingPending.fileIdentity
            )
            try writeJSONAtomically(updatedRequest, to: pendingURL)
            return true
        }

        if let existingReceipt {
            if let inspected, Self.lostWriteCount(identity: existingReceipt.fileIdentity,
                                                  generation: existingReceipt.fileGeneration, inspected: inspected) {
                throw DocumentReadError.unreadableDocument(path: validatedPath)
            }
            if Self.isDifferentReceiptGeneration(
                existing: existingReceipt.fileGeneration,
                incoming: fileGeneration
            ) {
                // Fresh on-disk generation (e.g. A -> B -> A revert, deletion + recreation, or
                // path reuse with identical bytes): let the review store decide without mixing
                // prior-generation metadata or deleting the prior receipt before completion.
                try writeJSONAtomically(makeAttempt(), to: pendingURL)
                return true
            }

            if isAutomatic {
                // Never delete or downgrade an explicit receipt for this generation.
                // A later automatic save can only add context it lacks.
                guard let novelMetadata = PersistedMCPReviewMetadataHashes.filterNovelFields(
                    existing: existingReceipt.metadataHashes,
                    incoming: normalizedMetadata,
                    preserveExisting: !existingReceipt.isAutomatic
                ) else {
                    return false
                }
                try writeJSONAtomically(
                    makeAttempt(metadata: novelMetadata, isAutomatic: true),
                    to: pendingURL
                )
                return true
            }

            let shouldEnrich = existingReceipt.isAutomatic
                || existingReceipt.isEnrichedBy(normalizedMetadata)
            guard shouldEnrich else {
                return false
            }
        }

        try writeJSONAtomically(makeAttempt(), to: pendingURL)
        return true
    }

    // MARK: - Consumption & Lifecycle (Mac App)

    /// Ensures the queue storage directories exist outside user libraries.
    public func ensureQueueDirectoriesExist() throws {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: queueDirectoryURL, withIntermediateDirectories: true)
            try fm.createDirectory(at: pendingDirectoryURL, withIntermediateDirectories: true)
            try fm.createDirectory(at: acknowledgedDirectoryURL, withIntermediateDirectories: true)
        } catch {
            throw MCPReviewQueueError.storageFailure(operation: "directory setup")
        }
    }

    /// Return readable requests even when another entry needs recovery. If nothing can
    /// be delivered, surface the failure so a blocked queue doesn't appear empty.
    public func pendingRequests(forLibraryID libraryID: UUID? = nil) throws -> [MCPReviewRequest] {
        try pendingBatch(forLibraryID: libraryID).requests
    }

    package func pendingBatch(forLibraryID libraryID: UUID?) throws -> (requests: [MCPReviewRequest], incomplete: Bool) {
        var info = stat()
        if Darwin.lstat(pendingDirectoryURL.path, &info) != 0, errno == ENOENT { return ([], false) }

        return try withExclusiveLock { try readPendingBatch(forLibraryID: libraryID) }
    }

    /// A preview must not even create queue directories or acquire a new lock file.
    /// On commit, serialize the check and move with verified submissions. Submit any
    /// automatic reviews after leaving this lock.
    func withNoPendingReviews<T>(
        libraryID: UUID, paths: Set<String>, preview: Bool, perform: () throws -> T
    ) throws -> T {
        func checked() throws -> T {
            var info = stat()
            if Darwin.lstat(pendingDirectoryURL.path, &info) == 0 || errno != ENOENT {
                let batch = try readPendingBatch(forLibraryID: libraryID)
                guard !batch.incomplete, !batch.requests.contains(where: { paths.contains($0.path) }) else {
                    throw ItemOperationError.changed
                }
            }
            return try perform()
        }
        return try preview ? checked() : withExclusiveLock(checked)
    }

    private func readPendingBatch(forLibraryID libraryID: UUID?) throws -> (requests: [MCPReviewRequest], incomplete: Bool) {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: pendingDirectoryURL.path)
        } catch {
            throw MCPReviewQueueError.storageFailure(operation: "list pending requests")
        }

        var requests: [MCPReviewRequest] = []
        var readFailure: Error?
        for name in names where name.hasSuffix(".json") {
            let fileURL = pendingDirectoryURL.appendingPathComponent(name, isDirectory: false)
            let request: MCPReviewRequest
            do {
                guard let pending = try readPending(at: fileURL) else { continue }
                request = pending
            } catch {
                readFailure = error
                continue
            }
            if let libraryID, request.libraryID != libraryID {
                continue
            }
            requests.append(request)
        }

        if requests.isEmpty, let readFailure { throw readFailure }
        requests.sort { lhs, rhs in
            if lhs.requestedAt != rhs.requestedAt {
                return lhs.requestedAt < rhs.requestedAt
            }
            if lhs.libraryID.uuidString != rhs.libraryID.uuidString {
                return lhs.libraryID.uuidString < rhs.libraryID.uuidString
            }
            if lhs.path != rhs.path {
                return lhs.path < rhs.path
            }
            return lhs.revision < rhs.revision
        }
        return (requests, readFailure != nil)
    }

    /// Completes a pending review request and records a durable deduplication receipt when
    /// `resolution` is `.applied` or `.alreadyReviewed`.
    ///
    /// Stale requests are removed from `pending/` without poisoning `acknowledged/`, so a later
    /// genuine revert to that revision can still be submitted if the bytes match on disk.
    ///
    /// If the pending file on disk was enriched or updated while `request` was in flight, the
    /// completed snapshot is still recorded in `acknowledged/` (for `.applied` / `.alreadyReviewed`)
    /// while the newer pending file is preserved on disk and wakes consumers so no enrichment is lost.
    ///
    /// Pass the metadata retained by the Inbox for applied requests. It may have preserved
    /// explicit fields that an older receipt could not identify.
    public func complete(
        _ request: MCPReviewRequest,
        resolution: MCPReviewRequestResolution,
        appliedMetadata: ReviewSubmissionMetadata? = nil,
        completedAt: Date = Date()
    ) throws {
        let shouldWake = try withExclusiveLock { () throws -> Bool in
            let fm = FileManager.default
            guard request.id == MCPReviewRequest.makeRequestID(
                libraryID: request.libraryID, path: request.path, revision: request.revision
            ) else { throw MCPReviewQueueError.storageFailure(operation: "validate request") }
            let pendingURL = requestFileURL(in: pendingDirectoryURL, requestID: request.id)

            // A library purge can remove the slot during delivery. Only a confirmed
            // absence permits a no-op. An unreadable slot may hold a newer attempt.
            guard let pendingOnDisk = try readPending(at: pendingURL) else { return false }
            let pendingWasUpdated = Self.hasPendingChangedSinceCapture(
                pendingOnDisk: pendingOnDisk, completedRequest: request
            )
            let isObsoleteGenerationRelativeToPending = pendingOnDisk.fileGeneration.map {
                $0 != request.fileGeneration
            } ?? false
            if isObsoleteGenerationRelativeToPending {
                // Pending on disk already belongs to a newer file generation than this late
                // completion; leave both `pending/` and `acknowledged/` intact and re-wake.
                return true
            }

            switch resolution {
            case .applied, .alreadyReviewed:
                let acknowledgedURL = requestFileURL(in: acknowledgedDirectoryURL, requestID: request.id)
                let existingReceipt = try readReceipt(requestID: request.id)

                let updatedReceipt: PersistedMCPReviewReceipt
                if let existingReceipt,
                   !Self.isDifferentReceiptGeneration(
                       existing: existingReceipt.fileGeneration,
                       incoming: request.fileGeneration
                   ) {
                    updatedReceipt = existingReceipt.merged(
                        with: request,
                        resolution: resolution,
                        appliedMetadata: appliedMetadata,
                        completedAt: completedAt
                    )
                } else {
                    updatedReceipt = PersistedMCPReviewReceipt(
                        requestID: request.id,
                        libraryID: request.libraryID,
                        path: request.path,
                        revision: request.revision,
                        resolution: resolution,
                        completedAt: completedAt,
                        isAutomatic: request.isAutomatic,
                        metadataHashes: PersistedMCPReviewMetadataHashes.from(appliedMetadata ?? request.metadata),
                        fileGeneration: request.fileGeneration,
                        fileIdentity: request.fileIdentity
                    )
                }

                try writeJSONAtomically(updatedReceipt, to: acknowledgedURL)
                if !pendingWasUpdated {
                    try? fm.removeItem(at: pendingURL)
                }
                pruneAcknowledgedReceiptsIfNeeded()
                return pendingWasUpdated

            case .stale:
                if !pendingWasUpdated {
                    try? fm.removeItem(at: pendingURL)
                }
                return pendingWasUpdated
            }
        }

        if shouldWake {
            wakeStreams.yieldAll()
        }
    }

    /// Removes all pending requests and durable deduplication receipts for `libraryID`.
    /// Never accesses or modifies any user library directory.
    public func removeLibrary(_ libraryID: UUID) throws {
        try removeEntries { $0 == libraryID }
    }

    /// Removes all pending requests and durable deduplication receipts for any library outside
    /// `allowedLibraryIDs`. Never accesses or modifies any user library directory.
    public func pruneLibraries(keeping allowedLibraryIDs: Set<UUID>) throws {
        try removeEntries { !allowedLibraryIDs.contains($0) }
    }

    private func removeEntries(where shouldRemoveLibrary: (UUID) -> Bool) throws {
        var info = stat()
        if Darwin.lstat(queueDirectoryURL.path, &info) != 0, errno == ENOENT { return }

        try withExclusiveLock {
            let fm = FileManager.default
            let decoder = makeDecoder()
            var failed = false
            for directory in [pendingDirectoryURL, acknowledgedDirectoryURL] {
                let names: [String]
                do {
                    names = try fm.contentsOfDirectory(atPath: directory.path)
                } catch {
                    failed = true
                    continue
                }
                for name in names where name.hasSuffix(".json") {
                    let url = directory.appendingPathComponent(name, isDirectory: false)
                    do {
                        guard let data = try readRecord(at: url) else { continue }
                        // Never infer ownership of an undecodable entry.
                        let id = directory == pendingDirectoryURL
                            ? try? decoder.decode(MCPReviewRequest.self, from: data).libraryID
                            : try? decoder.decode(PersistedMCPReviewReceipt.self, from: data).libraryID
                        if let id, shouldRemoveLibrary(id) { try fm.removeItem(at: url) }
                    } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
                        continue
                    } catch {
                        failed = true
                    }
                }
            }
            if failed { throw MCPReviewQueueError.storageFailure(operation: "remove library entries") }
        }
    }

    /// Returns `true` when `(libraryID, path, revision)` has already been durably acknowledged.
    public func hasAcknowledged(libraryID: UUID, path: String, revision: String) -> Bool {
        let requestID = MCPReviewRequest.makeRequestID(libraryID: libraryID, path: path, revision: revision)
        return (try? readReceipt(requestID: requestID)) != nil
    }

    // MARK: - On-Disk Validation (No Symlink Escapes)

    /// Validates that `request` still matches the live regular Markdown or HTML file on disk inside
    /// `library`, reusing `PinnedFileAccess`'s pinned root opening (rejecting swapped leaf/ancestor
    /// symlinks), `F_GETPATH` containment checks, canonical on-disk path casing verification, and
    /// volume-aware case-insensitive exclusions.
    public static func validateOnDisk(
        _ request: MCPReviewRequest,
        in library: LibraryRecord
    ) -> MCPReviewDiskValidation {
        guard request.libraryID == library.id else {
            return .stale(currentDiskRevision: nil)
        }

        let pinnedRoot: PinnedFileAccess.PinnedRoot
        do {
            pinnedRoot = try PinnedFileAccess.openPinnedRoot(for: library, expectedRootIdentity: library.rootIdentity)
        } catch {
            return .libraryUnavailable
        }
        defer { pinnedRoot.close() }

        guard (try? validateRelativePath(request.path, exclusions: library.exclusions)) != nil,
              (try? validateRevision(request.revision)) != nil else {
            return .stale(currentDiskRevision: nil)
        }

        do {
            let inspected = try PinnedFileAccess.inspectFileUnderPinnedRoot(
                pinnedRoot: pinnedRoot,
                library: library,
                path: request.path
            )
            guard inspected.canonicalPath == request.path.precomposedStringWithCanonicalMapping else {
                return .stale(currentDiskRevision: inspected.revision)
            }
            guard inspected.revision == request.revision else {
                return .stale(currentDiskRevision: inspected.revision)
            }
            return validateGeneration(request, inspected: inspected)
        } catch let readError as MCPReadError {
            switch readError {
            case .libraryUnavailable, .unreadableDocument:
                return .libraryUnavailable
            case .documentNotFound:
                // A legacy iCloud placeholder can occupy the logical path.
                if MCPReadService.offloadedDocument(in: library, path: request.path)?.path == request.path {
                    return .libraryUnavailable
                }
                return .stale(currentDiskRevision: nil)
            default:
                return .stale(currentDiskRevision: nil)
            }
        } catch {
            return .stale(currentDiskRevision: nil)
        }
    }

    static func validateGeneration(
        _ request: MCPReviewRequest, inspected: PinnedFileAccess.FileRevisionIdentity
    ) -> MCPReviewDiskValidation {
        guard let expected = request.fileGeneration else { return .matchesCurrentDisk }
        if let identity = request.fileIdentity, identity != inspected.fileIdentity {
            return .stale(currentDiskRevision: inspected.revision)
        }
        // A legacy combined fingerprint cannot distinguish a replacement
        // from an unreadable counter until the next successful read.
        if inspected.counterUnavailable { return .libraryUnavailable }
        if expected == inspected.fileGeneration { return .matchesCurrentDisk }
        if lostWriteCount(identity: request.fileIdentity, generation: expected, inspected: inspected) {
            return .libraryUnavailable
        }
        return .stale(currentDiskRevision: inspected.revision)
    }

    /// A previous count on this inode outweighs a later unsupported result.
    /// Different inodes and consistently counterless volumes need no retry.
    private static func lostWriteCount(
        identity: String?, generation: String?, inspected: PinnedFileAccess.FileRevisionIdentity
    ) -> Bool {
        guard let generation, identity == inspected.fileIdentity else { return false }
        return generation != identity && inspected.fileGeneration == inspected.fileIdentity
    }

    // MARK: - Input Validation

    static func validateRelativePath(_ rawPath: String, exclusions: [String]) throws -> String {
        guard !rawPath.isEmpty,
              !rawPath.contains("\0"),
              !rawPath.contains("\\") else {
            throw MCPReviewQueueError.invalidRelativePath
        }

        let rawComponents = LibraryFileSystem.pathComponents(rawPath)
        guard !rawComponents.isEmpty else {
            throw MCPReviewQueueError.invalidRelativePath
        }

        for component in rawComponents {
            if component.isEmpty || component == "." || component == ".." {
                throw MCPReviewQueueError.invalidRelativePath
            }
        }

        if LibraryFileSystem.isPathExcluded(relativePath: rawPath, exclusions: exclusions) {
            throw MCPReviewQueueError.excludedPath
        }

        let ext = (rawPath as NSString).pathExtension
        guard DocumentFormat.from(fileExtension: ext) != nil else {
            throw MCPReviewQueueError.unsupportedDocumentFormat
        }

        return rawPath
    }

    static func validateRevision(_ revision: String) throws -> String {
        guard DocumentRevisionHasher.isValidRevision(revision) else {
            throw MCPReviewQueueError.invalidRevisionFormat
        }
        return revision
    }

    // MARK: - Private Locking & Atomic Storage Helpers

    private func requestFileURL(in directory: URL, requestID: String) -> URL {
        directory.appendingPathComponent("\(requestID).json", isDirectory: false)
    }

    /// Only ENOENT means the slot is free. Never follow a link or replace an
    /// occupied slot after a permissions or I/O failure.
    private func readRecord(at url: URL) throws -> Data? {
        do {
            return try AppStateFileStorage.readBoundedRegularFile(
                inDirectoryFD: AT_FDCWD, name: url.path, fullPath: url.path, maxBytes: Self.maxRecordBytes
            )?.data
        } catch {
            throw MCPReviewQueueError.storageFailure(operation: "read record")
        }
    }

    private func readPending(at url: URL) throws -> MCPReviewRequest? {
        guard let data = try readRecord(at: url) else { return nil }
        guard let request = try? makeDecoder().decode(MCPReviewRequest.self, from: data),
              url.lastPathComponent == "\(request.id).json",
              request.id == MCPReviewRequest.makeRequestID(
                  libraryID: request.libraryID, path: request.path, revision: request.revision
              ) else {
            throw MCPReviewQueueError.storageFailure(operation: "validate pending request")
        }
        return request
    }

    private func readReceipt(requestID: String) throws -> PersistedMCPReviewReceipt? {
        let url = requestFileURL(in: acknowledgedDirectoryURL, requestID: requestID)
        // Invalid receipts cannot suppress delivery. An unreadable receipt may
        // still be valid, so propagate storage errors before any mutation.
        guard let data = try readRecord(at: url),
              let receipt = try? makeDecoder().decode(PersistedMCPReviewReceipt.self, from: data),
              receipt.resolution != .stale, receipt.requestID == requestID,
              requestID == MCPReviewRequest.makeRequestID(
                  libraryID: receipt.libraryID, path: receipt.path, revision: receipt.revision
              ) else { return nil }
        return receipt
    }

    private func withExclusiveLock<T>(_ body: () throws -> T) throws -> T {
        try ensureQueueDirectoriesExist()

        var lockFD: Int32 = -1
        while true {
            lockFD = Darwin.open(
                lockFileURL.path,
                O_CREAT | O_RDWR | O_CLOEXEC | O_EXLOCK,
                0o600
            )
            if lockFD >= 0 {
                break
            }
            if errno == EINTR {
                continue
            }
            throw MCPReviewQueueError.storageFailure(operation: "lock acquire")
        }
        defer {
            _ = Darwin.close(lockFD)
        }

        return try body()
    }

    private func writeJSONAtomically(_ value: some Encodable, to destinationURL: URL) throws {
        let encoder = makeEncoder()
        let data: Data
        do {
            data = try encoder.encode(value)
        } catch {
            throw MCPReviewQueueError.storageFailure(operation: "encode")
        }

        guard data.count <= Self.maxRecordBytes else {
            throw MCPReviewQueueError.storageFailure(operation: "record size")
        }

        let tempURL = queueDirectoryURL.appendingPathComponent(".tmp-\(UUID().uuidString)", isDirectory: false)
        let fd = Darwin.open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw MCPReviewQueueError.storageFailure(operation: "stage write")
        }

        var writeSucceeded = false
        defer {
            _ = Darwin.close(fd)
            if !writeSucceeded {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        let writeResult: Bool = data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return true }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let written = Darwin.write(
                    fd,
                    baseAddress.advanced(by: totalWritten),
                    rawBuffer.count - totalWritten
                )
                if written < 0 {
                    if errno == EINTR {
                        continue
                    }
                    return false
                }
                totalWritten += written
            }
            return true
        }

        guard writeResult else {
            throw MCPReviewQueueError.storageFailure(operation: "write")
        }

        guard syncFile(fd) == nil else {
            throw MCPReviewQueueError.storageFailure(operation: "sync")
        }

        guard Darwin.rename(tempURL.path, destinationURL.path) == 0 else {
            throw MCPReviewQueueError.storageFailure(operation: "commit")
        }
        writeSucceeded = true
    }

    private func pruneAcknowledgedReceiptsIfNeeded() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: acknowledgedDirectoryURL.path) else {
            return
        }
        let jsonNames = names.filter { $0.hasSuffix(".json") }
        guard jsonNames.count > maxAcknowledgedReceipts else {
            return
        }

        let decoder = makeDecoder()
        var entries: [(fileURL: URL, completedAt: Date)] = []
        entries.reserveCapacity(jsonNames.count)
        for name in jsonNames {
            let fileURL = acknowledgedDirectoryURL.appendingPathComponent(name, isDirectory: false)
            guard let data = try? readRecord(at: fileURL) else { continue }
            if let receipt = try? decoder.decode(PersistedMCPReviewReceipt.self, from: data) {
                entries.append((fileURL: fileURL, completedAt: receipt.completedAt))
            } else {
                entries.append((fileURL: fileURL, completedAt: .distantPast))
            }
        }

        entries.sort { lhs, rhs in
            if lhs.completedAt != rhs.completedAt {
                return lhs.completedAt < rhs.completedAt
            }
            return lhs.fileURL.lastPathComponent < rhs.fileURL.lastPathComponent
        }

        let overflow = max(0, entries.count - maxAcknowledgedReceipts)
        for entry in entries.prefix(overflow) {
            try? fm.removeItem(at: entry.fileURL)
        }
    }

    private static func inspectIfMatching(
        for validatedPath: String,
        expectedRevision: String,
        in library: LibraryRecord
    ) -> PinnedFileAccess.FileRevisionIdentity? {
        let pinnedRoot: PinnedFileAccess.PinnedRoot
        do {
            pinnedRoot = try PinnedFileAccess.openPinnedRoot(for: library, expectedRootIdentity: library.rootIdentity)
        } catch {
            return nil
        }
        defer { pinnedRoot.close() }

        guard let inspected = try? PinnedFileAccess.inspectFileUnderPinnedRoot(
                  pinnedRoot: pinnedRoot,
                  library: library,
                  path: validatedPath
              ),
              inspected.canonicalPath == validatedPath.precomposedStringWithCanonicalMapping,
              inspected.revision == expectedRevision else {
            return nil
        }
        return inspected
    }

    private static func isDifferentPendingGeneration(existing: String?, incoming: String?) -> Bool {
        guard let existing, let incoming else {
            return false
        }
        return existing != incoming
    }

    private static func isDifferentReceiptGeneration(existing: String?, incoming: String?) -> Bool {
        guard let incoming else {
            return false
        }
        return existing != incoming
    }

    private static func mergePendingMetadata(
        existingPending: MCPReviewRequest,
        existingReceipt: PersistedMCPReviewReceipt?,
        incoming: ReviewSubmissionMetadata?,
        incomingIsAutomatic: Bool
    ) -> ReviewSubmissionMetadata? {
        guard let incoming, !incoming.isEmpty else {
            return existingPending.metadata
        }

        // On promotion, an explicit value wins even if it matches an older receipt
        // and the pending automatic submission has since supplied a different value.
        if existingPending.isAutomatic && !incomingIsAutomatic {
            return ReviewSubmissionMetadata.merge(existing: existingPending.metadata, incoming: incoming)
        }

        let preservePendingExplicit = !existingPending.isAutomatic && incomingIsAutomatic
        let preserveReceiptExplicit = incomingIsAutomatic && existingReceipt?.isAutomatic == false

        let novelIncoming: ReviewSubmissionMetadata?
        if let receiptHashes = existingReceipt?.metadataHashes {
            novelIncoming = PersistedMCPReviewMetadataHashes.filterNovelFields(
                existing: receiptHashes,
                incoming: incoming,
                preserveExisting: preserveReceiptExplicit
            )
        } else {
            novelIncoming = incoming
        }

        return ReviewSubmissionMetadata.merge(
            existing: existingPending.metadata,
            incoming: novelIncoming,
            preserveExisting: preservePendingExplicit
        )
    }

    private static func hasPendingChangedSinceCapture(
        pendingOnDisk: MCPReviewRequest,
        completedRequest: MCPReviewRequest
    ) -> Bool {
        if pendingOnDisk.attemptID != completedRequest.attemptID {
            return true
        }
        if pendingOnDisk.fileGeneration != completedRequest.fileGeneration {
            return true
        }
        if pendingOnDisk.isAutomatic != completedRequest.isAutomatic {
            return true
        }
        if pendingOnDisk.metadata != completedRequest.metadata {
            return true
        }
        if pendingOnDisk.requestedAt.timeIntervalSince(completedRequest.requestedAt) >= 1.0 {
            return true
        }
        return false
    }

    private func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
