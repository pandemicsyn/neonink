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

    public init(stateURL: URL) {
        self.init(stateURL: stateURL, maxAcknowledgedReceipts: Self.defaultMaxAcknowledgedReceipts)
    }

    init(stateURL: URL, maxAcknowledgedReceipts: Int) {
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

    // MARK: - Submission (MCP Server -> Durable Queue)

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
        let requestID = MCPReviewRequest.makeRequestID(
            libraryID: library.id,
            path: validatedPath,
            revision: validatedRevision
        )

        let inserted = try withExclusiveLock {
            try reauthorize()
            let fileGeneration = Self.readFileGenerationIdentity(for: validatedPath, in: library)
            let pendingURL = requestFileURL(in: pendingDirectoryURL, requestID: requestID)
            let acknowledgedURL = requestFileURL(in: acknowledgedDirectoryURL, requestID: requestID)
            let fm = FileManager.default
            let decoder = makeDecoder()

            func makeAttempt(
                requestedAt attemptRequestedAt: Date = requestedAt,
                metadata attemptMetadata: ReviewSubmissionMetadata? = normalizedMetadata,
                isAutomatic attemptIsAutomatic: Bool = isAutomatic,
                fileGeneration attemptFileGeneration: String? = fileGeneration
            ) -> MCPReviewRequest {
                MCPReviewRequest(
                    id: requestID,
                    libraryID: library.id,
                    path: validatedPath,
                    revision: validatedRevision,
                    requestedAt: attemptRequestedAt,
                    metadata: attemptMetadata,
                    isAutomatic: attemptIsAutomatic,
                    attemptID: UUID().uuidString.lowercased(),
                    fileGeneration: attemptFileGeneration
                )
            }

            let existingReceipt: PersistedMCPReviewReceipt?
            if fm.fileExists(atPath: acknowledgedURL.path),
               let receiptData = try? Data(contentsOf: acknowledgedURL) {
                existingReceipt = try? decoder.decode(PersistedMCPReviewReceipt.self, from: receiptData)
            } else {
                existingReceipt = nil
            }

            if fm.fileExists(atPath: pendingURL.path) {
                guard let pendingData = try? Data(contentsOf: pendingURL),
                      let existingPending = try? decoder.decode(MCPReviewRequest.self, from: pendingData) else {
                    try writeJSONAtomically(makeAttempt(), to: pendingURL)
                    return true
                }

                if Self.isDifferentPendingGeneration(
                    existing: existingPending.fileGeneration,
                    incoming: fileGeneration
                ) {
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
                    fileGeneration: effectiveFileGeneration
                )
                try writeJSONAtomically(updatedRequest, to: pendingURL)
                return true
            }

            if let existingReceipt {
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
                    if !existingReceipt.isAutomatic {
                        // Explicit request was already acknowledged for this same generation. Never
                        // delete or downgrade the explicit receipt; only forward missing context.
                        guard let missingMetadata = existingReceipt.missingFields(from: normalizedMetadata) else {
                            return false
                        }
                        try writeJSONAtomically(
                            makeAttempt(metadata: missingMetadata, isAutomatic: true),
                            to: pendingURL
                        )
                        return true
                    }

                    guard let novelMetadata = PersistedMCPReviewMetadataHashes.filterNovelFields(
                        existing: existingReceipt.metadataHashes,
                        incoming: normalizedMetadata,
                        preserveExisting: false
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

                try writeJSONAtomically(makeAttempt(), to: pendingURL)
                return true
            }

            try writeJSONAtomically(makeAttempt(), to: pendingURL)
            return true
        }

        if inserted {
            wakeStreams.yieldAll()
        }
        return inserted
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

    /// Returns all currently pending durable review requests, optionally scoped to `libraryID`.
    public func pendingRequests(forLibraryID libraryID: UUID? = nil) throws -> [MCPReviewRequest] {
        guard FileManager.default.fileExists(atPath: pendingDirectoryURL.path) else {
            return []
        }

        return try withExclusiveLock {
            let fm = FileManager.default
            guard let names = try? fm.contentsOfDirectory(atPath: pendingDirectoryURL.path) else {
                return []
            }

            let decoder = makeDecoder()
            var requests: [MCPReviewRequest] = []
            for name in names where name.hasSuffix(".json") {
                let fileURL = pendingDirectoryURL.appendingPathComponent(name, isDirectory: false)
                guard let data = try? Data(contentsOf: fileURL),
                      let request = try? decoder.decode(MCPReviewRequest.self, from: data) else {
                    continue
                }
                if let libraryID, request.libraryID != libraryID {
                    continue
                }
                requests.append(request)
            }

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
            return requests
        }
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
    public func complete(
        _ request: MCPReviewRequest,
        resolution: MCPReviewRequestResolution,
        completedAt: Date = Date()
    ) throws {
        let shouldWake = try withExclusiveLock { () throws -> Bool in
            let fm = FileManager.default
            let pendingURL = requestFileURL(in: pendingDirectoryURL, requestID: request.id)

            // Only complete requests that are still pending. If a concurrent library removal
            // already purged `pending/` and `acknowledged/`, never recreate an acknowledged entry.
            guard fm.fileExists(atPath: pendingURL.path) else {
                return false
            }

            let decoder = makeDecoder()
            let pendingOnDisk: MCPReviewRequest?
            if let pendingData = try? Data(contentsOf: pendingURL) {
                pendingOnDisk = try? decoder.decode(MCPReviewRequest.self, from: pendingData)
            } else {
                pendingOnDisk = nil
            }

            let pendingWasUpdated = pendingOnDisk.map {
                Self.hasPendingChangedSinceCapture(pendingOnDisk: $0, completedRequest: request)
            } ?? false

            let isObsoleteGenerationRelativeToPending = pendingOnDisk?.fileGeneration.map {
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
                let existingReceipt: PersistedMCPReviewReceipt?
                if fm.fileExists(atPath: acknowledgedURL.path),
                   let receiptData = try? Data(contentsOf: acknowledgedURL) {
                    existingReceipt = try? decoder.decode(PersistedMCPReviewReceipt.self, from: receiptData)
                } else {
                    existingReceipt = nil
                }

                let updatedReceipt: PersistedMCPReviewReceipt
                if let existingReceipt,
                   !Self.isDifferentReceiptGeneration(
                       existing: existingReceipt.fileGeneration,
                       incoming: request.fileGeneration
                   ) {
                    updatedReceipt = existingReceipt.merged(
                        with: request,
                        resolution: resolution,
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
                        metadataHashes: PersistedMCPReviewMetadataHashes.from(request.metadata),
                        fileGeneration: request.fileGeneration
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
        guard FileManager.default.fileExists(atPath: queueDirectoryURL.path) else {
            return
        }

        try withExclusiveLock {
            let fm = FileManager.default
            let decoder = makeDecoder()

            if let pendingNames = try? fm.contentsOfDirectory(atPath: pendingDirectoryURL.path) {
                for name in pendingNames where name.hasSuffix(".json") {
                    let fileURL = pendingDirectoryURL.appendingPathComponent(name, isDirectory: false)
                    guard let data = try? Data(contentsOf: fileURL),
                          let request = try? decoder.decode(MCPReviewRequest.self, from: data),
                          request.libraryID == libraryID else {
                        continue
                    }
                    try? fm.removeItem(at: fileURL)
                }
            }

            if let ackNames = try? fm.contentsOfDirectory(atPath: acknowledgedDirectoryURL.path) {
                for name in ackNames where name.hasSuffix(".json") {
                    let fileURL = acknowledgedDirectoryURL.appendingPathComponent(name, isDirectory: false)
                    guard let data = try? Data(contentsOf: fileURL),
                          let receipt = try? decoder.decode(PersistedMCPReviewReceipt.self, from: data),
                          receipt.libraryID == libraryID else {
                        continue
                    }
                    try? fm.removeItem(at: fileURL)
                }
            }
        }
    }

    /// Removes all pending requests and durable deduplication receipts for any library outside
    /// `allowedLibraryIDs`. Never accesses or modifies any user library directory.
    public func pruneLibraries(keeping allowedLibraryIDs: Set<UUID>) throws {
        guard FileManager.default.fileExists(atPath: queueDirectoryURL.path) else {
            return
        }

        try withExclusiveLock {
            let fm = FileManager.default
            let decoder = makeDecoder()

            if let pendingNames = try? fm.contentsOfDirectory(atPath: pendingDirectoryURL.path) {
                for name in pendingNames where name.hasSuffix(".json") {
                    let fileURL = pendingDirectoryURL.appendingPathComponent(name, isDirectory: false)
                    guard let data = try? Data(contentsOf: fileURL),
                          let request = try? decoder.decode(MCPReviewRequest.self, from: data),
                          !allowedLibraryIDs.contains(request.libraryID) else {
                        continue
                    }
                    try? fm.removeItem(at: fileURL)
                }
            }

            if let ackNames = try? fm.contentsOfDirectory(atPath: acknowledgedDirectoryURL.path) {
                for name in ackNames where name.hasSuffix(".json") {
                    let fileURL = acknowledgedDirectoryURL.appendingPathComponent(name, isDirectory: false)
                    guard let data = try? Data(contentsOf: fileURL),
                          let receipt = try? decoder.decode(PersistedMCPReviewReceipt.self, from: data),
                          !allowedLibraryIDs.contains(receipt.libraryID) else {
                        continue
                    }
                    try? fm.removeItem(at: fileURL)
                }
            }
        }
    }

    /// Returns `true` when `(libraryID, path, revision)` has already been durably acknowledged.
    public func hasAcknowledged(libraryID: UUID, path: String, revision: String) -> Bool {
        let requestID = MCPReviewRequest.makeRequestID(libraryID: libraryID, path: path, revision: revision)
        let acknowledgedURL = requestFileURL(in: acknowledgedDirectoryURL, requestID: requestID)
        return FileManager.default.fileExists(atPath: acknowledgedURL.path)
    }

    // MARK: - On-Disk Validation (No Symlink Escapes)

    /// Validates that `request` still matches the live regular Markdown or HTML file on disk inside
    /// `library`, reusing `MCPFileAccess`'s pinned root opening (rejecting swapped leaf/ancestor
    /// symlinks), `F_GETPATH` containment checks, canonical on-disk path casing verification, and
    /// volume-aware case-insensitive exclusions.
    public static func validateOnDisk(
        _ request: MCPReviewRequest,
        in library: LibraryRecord
    ) -> MCPReviewDiskValidation {
        guard request.libraryID == library.id else {
            return .stale(currentDiskRevision: nil)
        }

        let pinnedRoot: MCPFileAccess.PinnedRoot
        do {
            pinnedRoot = try MCPFileAccess.openPinnedRoot(for: library)
        } catch {
            return .libraryUnavailable
        }
        defer { pinnedRoot.close() }

        guard (try? validateRelativePath(request.path, exclusions: library.exclusions)) != nil,
              (try? validateRevision(request.revision)) != nil else {
            return .stale(currentDiskRevision: nil)
        }

        do {
            let (actualRevision, canonicalPath) = try MCPFileAccess.hashFileWithCanonicalPathUnderPinnedRoot(
                pinnedRoot: pinnedRoot,
                library: library,
                path: request.path
            )
            guard canonicalPath == request.path.precomposedStringWithCanonicalMapping else {
                return .stale(currentDiskRevision: actualRevision)
            }
            if actualRevision == request.revision {
                return .matchesCurrentDisk
            }
            return .stale(currentDiskRevision: actualRevision)
        } catch let readError as MCPReadError {
            if case .libraryUnavailable = readError {
                return .libraryUnavailable
            }
            return .stale(currentDiskRevision: nil)
        } catch {
            return .stale(currentDiskRevision: nil)
        }
    }

    // MARK: - Input Validation

    static func validateRelativePath(_ rawPath: String, exclusions: [String]) throws -> String {
        guard !rawPath.isEmpty,
              !rawPath.contains("\0"),
              !rawPath.contains("\\"),
              !rawPath.hasPrefix("/"),
              !rawPath.hasSuffix("/") else {
            throw MCPReviewQueueError.invalidRelativePath
        }

        let rawComponents = rawPath.split(separator: "/", omittingEmptySubsequences: false)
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
        let utf8 = revision.utf8
        guard utf8.count == 64 else {
            throw MCPReviewQueueError.invalidRevisionFormat
        }
        for byte in utf8 {
            let isDigit = byte >= 48 && byte <= 57 // '0'...'9'
            let isLowerHex = byte >= 97 && byte <= 102 // 'a'...'f'
            guard isDigit || isLowerHex else {
                throw MCPReviewQueueError.invalidRevisionFormat
            }
        }
        return revision
    }

    // MARK: - Private Locking & Atomic Storage Helpers

    private func requestFileURL(in directory: URL, requestID: String) -> URL {
        directory.appendingPathComponent("\(requestID).json", isDirectory: false)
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

        _ = Darwin.fsync(fd)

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
            if let data = try? Data(contentsOf: fileURL),
               let receipt = try? decoder.decode(PersistedMCPReviewReceipt.self, from: data) {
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

        let overflow = entries.count - maxAcknowledgedReceipts
        for entry in entries.prefix(overflow) {
            try? fm.removeItem(at: entry.fileURL)
        }
    }

    private static func readFileGenerationIdentity(
        for validatedPath: String,
        in library: LibraryRecord
    ) -> String? {
        guard let (components, _) = try? MCPFileAccess.validateDocumentPath(
            validatedPath,
            exclusions: library.exclusions
        ) else {
            return nil
        }

        let pinnedRoot: MCPFileAccess.PinnedRoot
        do {
            pinnedRoot = try MCPFileAccess.openPinnedRoot(for: library)
        } catch {
            return nil
        }
        defer { pinnedRoot.close() }

        guard !MCPFileAccess.isPathExcluded(
            relativePath: validatedPath,
            exclusions: library.exclusions,
            isCaseSensitiveVolume: pinnedRoot.isCaseSensitiveVolume,
            isDirectory: false
        ) else {
            return nil
        }

        var currentDirFD = pinnedRoot.fd
        var ownsCurrentDirFD = false
        defer {
            if ownsCurrentDirFD {
                _ = Darwin.close(currentDirFD)
            }
        }

        for dirComponent in components.dropLast() {
            let nextDirFD = Darwin.openat(
                currentDirFD,
                dirComponent,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
            guard nextDirFD >= 0 else {
                return nil
            }
            if let dirRealPath = MCPFileAccess.realPathForFD(nextDirFD),
               MCPFileAccess.isPackageDirectory(atRealPath: dirRealPath) {
                _ = Darwin.close(nextDirFD)
                return nil
            }
            if ownsCurrentDirFD {
                _ = Darwin.close(currentDirFD)
            }
            currentDirFD = nextDirFD
            ownsCurrentDirFD = true
        }

        let fileName = components[components.count - 1]
        let fileFD = Darwin.openat(
            currentDirFD,
            fileName,
            O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        )
        guard fileFD >= 0 else {
            return nil
        }
        defer { _ = Darwin.close(fileFD) }

        var st = stat()
        guard Darwin.fstat(fileFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }

        guard (try? MCPFileAccess.verifyPinnedRootUnchanged(pinnedRoot)) != nil,
              let realFilePath = MCPFileAccess.realPathForFD(fileFD),
              let canonicalPath = MCPFileAccess.relativePath(
                  fromRootRealPath: pinnedRoot.realPath,
                  toFileRealPath: realFilePath,
                  isCaseSensitive: pinnedRoot.isCaseSensitiveVolume
              ),
              canonicalPath == validatedPath.precomposedStringWithCanonicalMapping,
              !MCPFileAccess.isPathExcluded(
                  relativePath: canonicalPath,
                  exclusions: library.exclusions,
                  isCaseSensitiveVolume: pinnedRoot.isCaseSensitiveVolume,
                  isDirectory: false
              ),
              !MCPFileAccess.hasPackageAncestorOnDisk(
                  realRelativePath: canonicalPath,
                  pinnedRootRealPath: pinnedRoot.realPath,
                  includeLeaf: false
              ) else {
            return nil
        }

        let payload = [
            String(st.st_dev),
            String(st.st_ino),
            String(st.st_size),
            String(st.st_gen),
            String(st.st_birthtimespec.tv_sec),
            String(st.st_birthtimespec.tv_nsec),
            String(st.st_mtimespec.tv_sec),
            String(st.st_mtimespec.tv_nsec),
            String(st.st_ctimespec.tv_sec),
            String(st.st_ctimespec.tv_nsec)
        ].joined(separator: ":")

        let digest = DocumentRevisionHasher.sha256Hex(data: Data("file_gen\0\(payload)".utf8))
        return String(digest.prefix(16))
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

        let pendingMeta = existingPending.metadata
        let receiptHashes = existingReceipt?.metadataHashes
        let preservePendingExplicit = !existingPending.isAutomatic && incomingIsAutomatic
        let preserveReceiptExplicit = incomingIsAutomatic && existingReceipt?.isAutomatic == false

        let nextTitle = mergeTextField(
            pending: pendingMeta?.title,
            receiptHash: receiptHashes?.title,
            incoming: incoming.title,
            hash: PersistedMCPReviewMetadataHashes.hashTitle,
            preservePending: preservePendingExplicit,
            preserveReceipt: preserveReceiptExplicit
        )
        let nextMessage = mergeTextField(
            pending: pendingMeta?.message,
            receiptHash: receiptHashes?.message,
            incoming: incoming.message,
            hash: PersistedMCPReviewMetadataHashes.hashMessage,
            preservePending: preservePendingExplicit,
            preserveReceipt: preserveReceiptExplicit
        )
        let nextAgent = mergeTextField(
            pending: pendingMeta?.agent,
            receiptHash: receiptHashes?.agent,
            incoming: incoming.agent,
            hash: PersistedMCPReviewMetadataHashes.hashAgent,
            preservePending: preservePendingExplicit,
            preserveReceipt: preserveReceiptExplicit
        )
        let nextSession = mergeSessionField(
            pending: pendingMeta?.session,
            receiptHashes: receiptHashes,
            incoming: incoming.session,
            preservePending: preservePendingExplicit,
            preserveReceipt: preserveReceiptExplicit
        )

        let merged = ReviewSubmissionMetadata(
            title: nextTitle,
            message: nextMessage,
            agent: nextAgent,
            session: nextSession
        )
        return merged.isEmpty ? nil : merged
    }

    private static func mergeTextField(
        pending: String?,
        receiptHash: String?,
        incoming: String?,
        hash: (String) -> String,
        preservePending: Bool,
        preserveReceipt: Bool
    ) -> String? {
        guard let incoming else {
            return pending
        }
        if let pending {
            return preservePending ? pending : incoming
        }
        if preserveReceipt {
            return receiptHash == nil ? incoming : nil
        }
        return hash(incoming) != receiptHash ? incoming : nil
    }

    private static func mergeSessionField(
        pending: ReviewSessionReference?,
        receiptHashes: PersistedMCPReviewMetadataHashes?,
        incoming: ReviewSessionReference?,
        preservePending: Bool,
        preserveReceipt: Bool
    ) -> ReviewSessionReference? {
        guard let incoming, !incoming.isEmpty else {
            return pending
        }

        guard let pending, !pending.isEmpty else {
            return PersistedMCPReviewMetadataHashes.filterNovelSession(
                existing: receiptHashes,
                incoming: incoming,
                preserveExisting: preserveReceipt
            )
        }

        if preservePending {
            if pending.id != nil {
                if pending.provider == nil,
                   let incomingProvider = incoming.provider,
                   incoming.id == nil || incoming.id == pending.id {
                    let enriched = ReviewSessionReference(
                        provider: incomingProvider,
                        id: pending.id,
                        url: pending.url
                    )
                    return enriched.isEmpty ? pending : enriched
                }
                return pending
            }
            if let incomingID = incoming.id,
               incoming.provider == nil || incoming.provider == pending.provider {
                let enriched = ReviewSessionReference(
                    provider: pending.provider ?? incoming.provider,
                    id: incomingID,
                    url: incoming.url
                )
                return enriched.isEmpty ? pending : enriched
            }
            return pending
        }

        // If `pending` holds a provider-only follow-up for an already-acknowledged session ID,
        // retrying the already-acknowledged provider-less session ID must remain a no-op.
        if pending.id == nil,
           incoming.provider == nil,
           incoming.id != nil,
           PersistedMCPReviewMetadataHashes.filterNovelSession(
               existing: receiptHashes,
               incoming: incoming,
               preserveExisting: false
           ) == nil {
            return pending
        }

        // Avoid stripping an existing provider when retrying the same session ID without a provider.
        if pending.id != nil,
           pending.id == incoming.id,
           incoming.provider == nil {
            return pending
        }

        return ReviewSessionReference.merge(existing: pending, incoming: incoming)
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
