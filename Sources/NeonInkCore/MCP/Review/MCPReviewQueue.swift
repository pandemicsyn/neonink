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
    /// Returns `true` when a new request was queued, or `false` when an identical request for the
    /// same `(library.id, path, revision)` is already pending or has already been processed.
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
        reauthorize: () throws -> Void = {}
    ) throws -> Bool {
        let validatedPath = try Self.validateRelativePath(path, exclusions: library.exclusions)
        let validatedRevision = try Self.validateRevision(revision)

        let request = MCPReviewRequest(
            libraryID: library.id,
            path: validatedPath,
            revision: validatedRevision,
            requestedAt: requestedAt
        )

        let inserted = try withExclusiveLock {
            try reauthorize()
            let pendingURL = requestFileURL(in: pendingDirectoryURL, requestID: request.id)
            let acknowledgedURL = requestFileURL(in: acknowledgedDirectoryURL, requestID: request.id)
            let fm = FileManager.default

            if fm.fileExists(atPath: pendingURL.path) || fm.fileExists(atPath: acknowledgedURL.path) {
                return false
            }

            try writeJSONAtomically(request, to: pendingURL)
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
    public func complete(
        _ request: MCPReviewRequest,
        resolution: MCPReviewRequestResolution,
        completedAt: Date = Date()
    ) throws {
        try withExclusiveLock {
            let fm = FileManager.default
            let pendingURL = requestFileURL(in: pendingDirectoryURL, requestID: request.id)

            // Only complete requests that are still pending. If a concurrent library removal
            // already purged `pending/` and `acknowledged/`, never recreate an acknowledged entry.
            guard fm.fileExists(atPath: pendingURL.path) else {
                return
            }

            switch resolution {
            case .applied, .alreadyReviewed:
                let acknowledgedURL = requestFileURL(in: acknowledgedDirectoryURL, requestID: request.id)
                if !fm.fileExists(atPath: acknowledgedURL.path) {
                    let receipt = PersistedMCPReviewReceipt(
                        requestID: request.id,
                        libraryID: request.libraryID,
                        path: request.path,
                        revision: request.revision,
                        resolution: resolution,
                        completedAt: completedAt
                    )
                    try writeJSONAtomically(receipt, to: acknowledgedURL)
                }
                try? fm.removeItem(at: pendingURL)
                pruneAcknowledgedReceiptsIfNeeded()

            case .stale:
                try? fm.removeItem(at: pendingURL)
            }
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
