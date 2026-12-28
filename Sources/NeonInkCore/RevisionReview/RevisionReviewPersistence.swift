import Darwin
import Foundation

// MARK: - Explicit Persisted Schema Enums (Schema v1)

/// Persisted document format decoupled from `DocumentFormat` so future public enum cases cannot
/// silently break or fail-close the entire v1 `RevisionReview/state.json` file.
enum PersistedDocumentFormat: Codable, Equatable, Hashable, Sendable {
    case markdown
    case html
    case unknown(String)

    init(format: DocumentFormat) {
        switch format {
        case .markdown:
            self = .markdown
        case .html:
            self = .html
        }
    }

    func resolved(fallback: DocumentFormat) -> DocumentFormat {
        switch self {
        case .markdown:
            return .markdown
        case .html:
            return .html
        case .unknown:
            return fallback
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        switch raw {
        case "markdown":
            self = .markdown
        case "html":
            self = .html
        default:
            self = .unknown(raw)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .markdown:
            try container.encode("markdown")
        case .html:
            try container.encode("html")
        case .unknown(let raw):
            try container.encode(raw)
        }
    }
}

/// Persisted baseline trigger decoupled from `RevisionBaselineTrigger` so unknown values degrade
/// per record instead of failing the entire store decode.
enum PersistedBaselineTrigger: Codable, Equatable, Hashable, Sendable {
    case reviewStarted
    case commentCreated
    case explicitAdvance
    case unknown(String)

    init(trigger: RevisionBaselineTrigger) {
        switch trigger {
        case .reviewStarted:
            self = .reviewStarted
        case .commentCreated:
            self = .commentCreated
        case .explicitAdvance:
            self = .explicitAdvance
        }
    }

    var publicTrigger: RevisionBaselineTrigger {
        switch self {
        case .reviewStarted, .unknown:
            return .reviewStarted
        case .commentCreated:
            return .commentCreated
        case .explicitAdvance:
            return .explicitAdvance
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        switch raw {
        case "reviewStarted":
            self = .reviewStarted
        case "commentCreated":
            self = .commentCreated
        case "explicitAdvance":
            self = .explicitAdvance
        default:
            self = .unknown(raw)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .reviewStarted:
            try container.encode("reviewStarted")
        case .commentCreated:
            try container.encode("commentCreated")
        case .explicitAdvance:
            try container.encode("explicitAdvance")
        case .unknown(let raw):
            try container.encode(raw)
        }
    }
}

/// Persisted subset of `RevisionBaselineSnapshotUnavailableReason` containing only storable cases.
///
/// Encoding preserves exact schema v1 JSON wire compatibility (`{"evictedForBudget":{}}`,
/// `{"exceedsPerDocumentLimit":{"actualBytes":...,"limitBytes":...}}`) without relying on Swift's
/// synthesized `Codable` for the public API enum. Decoding accepts the v1 keyed-object wire
/// format and degrades unknown future cases to `.unknown` (surfaced per record as `.notCaptured`)
/// rather than throwing `corruptedStateFile` for the whole store.
enum PersistedSnapshotUnavailableReason: Codable, Equatable, Hashable, Sendable {
    case notCaptured
    case exceedsPerDocumentLimit(actualBytes: Int, limitBytes: Int)
    case exceedsTotalBudget(actualBytes: Int, budgetBytes: Int)
    case evictedForBudget
    case expired
    case missingFromStorage
    case corruptedSnapshot
    case unknown

    private struct DynamicKey: CodingKey {
        let stringValue: String
        let intValue: Int?

        init(stringValue: String) {
            self.stringValue = stringValue
            self.intValue = nil
        }

        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }
    }

    private struct EmptyPayload: Codable {}

    private struct PerDocumentLimitPayload: Codable {
        let actualBytes: Int
        let limitBytes: Int
    }

    private struct TotalBudgetPayload: Codable {
        let actualBytes: Int
        let budgetBytes: Int
    }

    var publicReason: RevisionBaselineSnapshotUnavailableReason {
        switch self {
        case .notCaptured, .unknown:
            return .notCaptured
        case .exceedsPerDocumentLimit(let actualBytes, let limitBytes):
            return .exceedsPerDocumentLimit(actualBytes: actualBytes, limitBytes: limitBytes)
        case .exceedsTotalBudget(let actualBytes, let budgetBytes):
            return .exceedsTotalBudget(actualBytes: actualBytes, budgetBytes: budgetBytes)
        case .evictedForBudget:
            return .evictedForBudget
        case .expired:
            return .expired
        case .missingFromStorage:
            return .missingFromStorage
        case .corruptedSnapshot:
            return .corruptedSnapshot
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicKey.self)
        guard container.allKeys.count == 1, let key = container.allKeys.first else {
            self = .unknown
            return
        }

        switch key.stringValue {
        case "notCaptured":
            self = .notCaptured
        case "evictedForBudget":
            self = .evictedForBudget
        case "expired":
            self = .expired
        case "missingFromStorage":
            self = .missingFromStorage
        case "corruptedSnapshot":
            self = .corruptedSnapshot
        case "exceedsPerDocumentLimit":
            if let payload = try? container.decode(PerDocumentLimitPayload.self, forKey: key) {
                self = .exceedsPerDocumentLimit(
                    actualBytes: payload.actualBytes,
                    limitBytes: payload.limitBytes
                )
            } else {
                self = .corruptedSnapshot
            }
        case "exceedsTotalBudget":
            if let payload = try? container.decode(TotalBudgetPayload.self, forKey: key) {
                self = .exceedsTotalBudget(
                    actualBytes: payload.actualBytes,
                    budgetBytes: payload.budgetBytes
                )
            } else {
                self = .corruptedSnapshot
            }
        default:
            self = .unknown
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DynamicKey.self)
        switch self {
        case .notCaptured, .unknown:
            try container.encode(EmptyPayload(), forKey: DynamicKey(stringValue: "notCaptured"))
        case .exceedsPerDocumentLimit(let actualBytes, let limitBytes):
            try container.encode(
                PerDocumentLimitPayload(actualBytes: actualBytes, limitBytes: limitBytes),
                forKey: DynamicKey(stringValue: "exceedsPerDocumentLimit")
            )
        case .exceedsTotalBudget(let actualBytes, let budgetBytes):
            try container.encode(
                TotalBudgetPayload(actualBytes: actualBytes, budgetBytes: budgetBytes),
                forKey: DynamicKey(stringValue: "exceedsTotalBudget")
            )
        case .evictedForBudget:
            try container.encode(EmptyPayload(), forKey: DynamicKey(stringValue: "evictedForBudget"))
        case .expired:
            try container.encode(EmptyPayload(), forKey: DynamicKey(stringValue: "expired"))
        case .missingFromStorage:
            try container.encode(EmptyPayload(), forKey: DynamicKey(stringValue: "missingFromStorage"))
        case .corruptedSnapshot:
            try container.encode(EmptyPayload(), forKey: DynamicKey(stringValue: "corruptedSnapshot"))
        }
    }
}

// MARK: - Internal Codable Schema

struct PersistedBaselineSnapshot: Codable, Equatable, Hashable, Sendable {
    var fileName: String
    var byteCount: Int
    var contentSHA256: String
    var capturedAt: Date
}

struct PersistedReviewBaseline: Codable, Equatable, Hashable, Sendable {
    var authority: DocumentRevisionAuthority
    var format: PersistedDocumentFormat
    var trigger: PersistedBaselineTrigger
    var capturedAt: Date
    var snapshot: PersistedBaselineSnapshot?
    var snapshotUnavailableReason: PersistedSnapshotUnavailableReason?

    init(
        authority: DocumentRevisionAuthority,
        format: DocumentFormat,
        trigger: RevisionBaselineTrigger,
        capturedAt: Date,
        snapshot: PersistedBaselineSnapshot?,
        snapshotUnavailableReason: PersistedSnapshotUnavailableReason?
    ) {
        self.authority = authority
        self.format = PersistedDocumentFormat(format: format)
        self.trigger = PersistedBaselineTrigger(trigger: trigger)
        self.capturedAt = capturedAt
        self.snapshot = snapshot
        self.snapshotUnavailableReason = snapshotUnavailableReason
    }

    func metadata(
        for documentID: DocumentID,
        overrideUnavailableReason: RevisionBaselineSnapshotUnavailableReason? = nil
    ) -> RevisionBaselineMetadata {
        if let overrideUnavailableReason {
            return RevisionBaselineMetadata(
                documentID: documentID,
                format: format.resolved(fallback: documentID.format),
                authority: authority,
                trigger: trigger.publicTrigger,
                capturedAt: capturedAt,
                snapshotByteCount: nil,
                snapshotUnavailableReason: overrideUnavailableReason
            )
        }
        return RevisionBaselineMetadata(
            documentID: documentID,
            format: format.resolved(fallback: documentID.format),
            authority: authority,
            trigger: trigger.publicTrigger,
            capturedAt: capturedAt,
            snapshotByteCount: snapshot?.byteCount,
            snapshotUnavailableReason: snapshotUnavailableReason?.publicReason
        )
    }
}

struct PersistedDocumentApproval: Codable, Equatable, Hashable, Sendable {
    var authority: DocumentRevisionAuthority
    var approvedBy: RevisionApprovalActor
    var approvedAt: Date

    func record(for documentID: DocumentID) -> RevisionApprovalRecord {
        RevisionApprovalRecord(
            documentID: documentID,
            authority: authority,
            approvedBy: approvedBy,
            approvedAt: approvedAt
        )
    }
}

struct PersistedDocumentReviewRecord: Codable, Equatable, Sendable {
    var documentID: DocumentID
    var format: PersistedDocumentFormat
    var lastObservedAuthority: DocumentRevisionAuthority?
    var isDeleted: Bool
    var deletedAt: Date?
    var baseline: PersistedReviewBaseline?
    var approval: PersistedDocumentApproval?

    func hasReview(after stagedAt: Date?) -> Bool {
        guard let stagedAt else { return false }
        return (baseline?.capturedAt ?? .distantPast) > stagedAt || (approval?.approvedAt ?? .distantPast) > stagedAt
    }

    init(
        documentID: DocumentID,
        format: DocumentFormat? = nil,
        lastObservedAuthority: DocumentRevisionAuthority? = nil,
        isDeleted: Bool = false,
        deletedAt: Date? = nil,
        baseline: PersistedReviewBaseline? = nil,
        approval: PersistedDocumentApproval? = nil
    ) {
        self.documentID = documentID
        self.format = PersistedDocumentFormat(format: format ?? documentID.format)
        self.lastObservedAuthority = lastObservedAuthority
        self.isDeleted = isDeleted
        self.deletedAt = deletedAt
        self.baseline = baseline
        self.approval = approval
    }
}

struct PersistedLibraryReviewRecord: Codable, Equatable, Sendable {
    var libraryID: UUID
    var documents: [String: PersistedDocumentReviewRecord]

    init(libraryID: UUID, documents: [String: PersistedDocumentReviewRecord] = [:]) {
        self.libraryID = libraryID
        self.documents = documents
    }
}

struct PersistedRevisionReviewStore: Codable, Equatable, Sendable {
    var completedRenames: [String: UUID]?
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var libraries: [String: PersistedLibraryReviewRecord]

    init(
        schemaVersion: Int = PersistedRevisionReviewStore.currentSchemaVersion,
        libraries: [String: PersistedLibraryReviewRecord] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.libraries = libraries
    }

    func libraryKey(for libraryID: UUID) -> String {
        libraryID.uuidString
    }
}

private struct RevisionReviewSchemaProbe: Decodable {
    let schemaVersion: Int
}

enum SnapshotReadFailure: Error, Equatable, Sendable {
    case missing
    case corrupted
}

// MARK: - Isolated Storage Engine

struct RevisionReviewStorageEngine: Sendable {
    static let storageDirectoryName = "RevisionReview"
    static let stateFileName = "state.json"
    static let snapshotsDirectoryName = "snapshots"
    static let maxStateFileBytes = 32 * 1024 * 1024
    static let maxSnapshotFileBytes = 32 * 1024 * 1024

    let stateURL: URL
    let stateDirectoryURL: URL
    let storageDirectoryURL: URL
    let storeFileURL: URL
    let snapshotsDirectoryURL: URL

    init(stateURL: URL) {
        let standardizedStateURL = stateURL.standardizedFileURL
        let stateDirectory = standardizedStateURL
            .deletingLastPathComponent()
            .standardizedFileURL
        let storageDir = stateDirectory
            .appendingPathComponent(Self.storageDirectoryName, isDirectory: true)
            .standardizedFileURL

        self.stateURL = standardizedStateURL
        self.stateDirectoryURL = stateDirectory
        self.storageDirectoryURL = storageDir
        self.storeFileURL = storageDir.appendingPathComponent(Self.stateFileName, isDirectory: false)
        self.snapshotsDirectoryURL = storageDir.appendingPathComponent(Self.snapshotsDirectoryName, isDirectory: true)
    }

    static func isCanonicalSnapshotFileName(_ fileName: String) -> Bool {
        guard fileName.hasSuffix(".utf8") else {
            return false
        }
        let stem = String(fileName.dropLast(5))
        return AppStateFileStorage.isCanonicalUUIDString(stem)
    }

    static func isCanonicalStateTempFileName(_ fileName: String) -> Bool {
        let prefix = ".\(Self.stateFileName)."
        let suffix = ".tmp"
        guard fileName.hasPrefix(prefix), fileName.hasSuffix(suffix) else {
            return false
        }
        let uuidPart = String(fileName.dropFirst(prefix.count).dropLast(suffix.count))
        return AppStateFileStorage.isCanonicalUUIDString(uuidPart)
    }

    static func isCanonicalSnapshotTempFileName(_ fileName: String) -> Bool {
        guard fileName.hasPrefix("."), fileName.hasSuffix(".tmp") else {
            return false
        }
        let inner = fileName.dropFirst().dropLast(4)
        // Canonical snapshot name (36 + 5 = 41) + "." (1) + canonical temp UUID (36) = 78.
        guard inner.count == 78 else {
            return false
        }
        let separatorIndex = inner.index(inner.startIndex, offsetBy: 41)
        guard inner[separatorIndex] == "." else {
            return false
        }
        let snapshotName = String(inner[..<separatorIndex])
        let tempUUID = String(inner[inner.index(after: separatorIndex)...])
        return isCanonicalSnapshotFileName(snapshotName)
            && AppStateFileStorage.isCanonicalUUIDString(tempUUID)
    }

    func hasRecords(forLibraryID libraryID: UUID) throws -> Bool {
        let state = try loadState(mode: .probe).state
        return state.libraries[state.libraryKey(for: libraryID)]?.documents.isEmpty == false
    }

    /// state.json is replaced atomically. Lock a stable sibling across staging, publication
    /// and cleanup, including cleanup by another instance opening the store.
    struct Transaction {
        let directory: Int32
        let lock: Int32

        func finish() {
            _ = Darwin.close(lock)
            _ = Darwin.close(directory)
        }

        enum Version: Equatable, Sendable {
            case missing
            case file(device: dev_t, inode: ino_t, seconds: Int, nanoseconds: Int)

            static func inspect(directory: Int32, path: String) -> Self? {
                var info = stat()
                guard fstatat(directory, path, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    return errno == ENOENT ? .missing : nil
                }
                guard info.st_mode & S_IFMT == S_IFREG else { return nil }
                return .file(device: info.st_dev, inode: info.st_ino, seconds: info.st_ctimespec.tv_sec, nanoseconds: info.st_ctimespec.tv_nsec)
            }
        }

        var version: Version? {
            Version.inspect(directory: directory, path: RevisionReviewStorageEngine.stateFileName)
        }
    }

    /// Only use the path as a cache hint. All content reads use pinned directories.
    var currentVersion: Transaction.Version? {
        Transaction.Version.inspect(directory: AT_FDCWD, path: storeFileURL.path)
    }

    enum LoadMode {
        case open, refresh, probe
    }

    func beginTransaction() throws -> Transaction {
        let directory = try openOrCreateStorageDirectoryFD()
        do {
            return try lockDirectory(directory)
        } catch {
            _ = Darwin.close(directory)
            throw error
        }
    }

    private func lockDirectory(_ directory: Int32) throws -> Transaction {
        var fd: Int32
        repeat {
            fd = openat(directory, "state.lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK, 0o600)
        } while fd < 0 && errno == EINTR
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            if fd >= 0 { _ = Darwin.close(fd) }
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "lock state", path: storageDirectoryURL.path, underlyingDescription: "Could not lock revision review state."
            )
        }
        return Transaction(directory: directory, lock: fd)
    }

    /// Loads `RevisionReview/state.json` from its pinned storage directory.
    ///
    /// Performs lightweight non-following `fstatat` checks (existence, regular-file type, and
    /// expected byte count) for referenced baseline snapshots so app launch avoids eagerly reading,
    /// UTF-8 decoding, and SHA-256 hashing up to 32 MiB of snapshot files. Full cryptographic
    /// content verification runs on demand when a document's baseline metadata, snapshot text,
    /// or diff is accessed.
    func loadState(mode: LoadMode = .open) throws -> (state: PersistedRevisionReviewStore, version: Transaction.Version?) {
        guard let baseFD = try openBaseDirectory(createIfMissing: false) else {
            return (PersistedRevisionReviewStore(), .missing)
        }
        defer { _ = Darwin.close(baseFD) }

        guard let storageDirFD = try openChildDirectory(
            parentFD: baseFD,
            name: Self.storageDirectoryName,
            fullPath: storageDirectoryURL.path,
            createIfMissing: false
        ) else {
            return (PersistedRevisionReviewStore(), .missing)
        }
        defer { _ = Darwin.close(storageDirFD) }

        if mode == .open {
            let transaction = try lockDirectory(storageDirFD)
            defer { _ = Darwin.close(transaction.lock) }
            return (try loadState(in: storageDirFD), transaction.version)
        }
        // Sample before reading. If publication races the read, the next lookup
        // will detect the replacement and refresh again.
        let version = Transaction.Version.inspect(directory: storageDirFD, path: Self.stateFileName)
        return (try loadState(in: storageDirFD, mode: mode), version)
    }

    func loadState(in storageDirFD: Int32, mode: LoadMode = .open) throws -> PersistedRevisionReviewStore {
        let reconcileSnapshots = mode != .probe
        let snapshotsDirFD = reconcileSnapshots ? try openChildDirectory(
            parentFD: storageDirFD,
            name: Self.snapshotsDirectoryName,
            fullPath: snapshotsDirectoryURL.path,
            createIfMissing: false
        ) : nil
        defer {
            if let snapshotsDirFD {
                _ = Darwin.close(snapshotsDirFD)
            }
        }

        if mode == .open { sweepStaleStateTempFiles(inStorageDirFD: storageDirFD) }

        let readResult: (data: Data, stat: PinnedRegularFileStat)?
        do {
            readResult = try AppStateFileStorage.readBoundedRegularFile(
                inDirectoryFD: storageDirFD,
                name: Self.stateFileName,
                fullPath: storeFileURL.path,
                maxBytes: Self.maxStateFileBytes
            )
        } catch let error as AppStateFileStorageError {
            throw mapStateReadError(error)
        }

        guard let data = readResult?.data else {
            if mode == .open, let snapshotsDirFD {
                pruneOrphanSnapshots(inSnapshotsDirFD: snapshotsDirFD, keeping: [])
            }
            return PersistedRevisionReviewStore()
        }

        let decoder = JSONDecoder()
        var decoded: PersistedRevisionReviewStore
        do {
            decoded = try decoder.decode(PersistedRevisionReviewStore.self, from: data)
        } catch {
            // Probe only after a decoding failure so valid stores are parsed once.
            if let probe = try? decoder.decode(RevisionReviewSchemaProbe.self, from: data),
               probe.schemaVersion > PersistedRevisionReviewStore.currentSchemaVersion || probe.schemaVersion < 1 {
                throw RevisionReviewStoreError.unsupportedSchemaVersion(
                    found: probe.schemaVersion,
                    supported: PersistedRevisionReviewStore.currentSchemaVersion
                )
            }
            throw RevisionReviewStoreError.corruptedStateFile(
                path: storeFileURL.path,
                underlyingDescription: error.localizedDescription
            )
        }

        if decoded.schemaVersion > PersistedRevisionReviewStore.currentSchemaVersion || decoded.schemaVersion < 1 {
            throw RevisionReviewStoreError.unsupportedSchemaVersion(
                found: decoded.schemaVersion,
                supported: PersistedRevisionReviewStore.currentSchemaVersion
            )
        }

        // Validate persisted authorities and check referenced snapshots with stat-only metadata
        // checks (existence, regular-file type, expected byte count) without eager content hashing.
        var referencedFiles = Set<String>()
        for (libKey, var library) in decoded.libraries {
            guard libKey == decoded.libraryKey(for: library.libraryID) else {
                throw RevisionReviewStoreError.corruptedStateFile(path: storeFileURL.path, underlyingDescription: "Library identity mismatch.")
            }
            var changed = false
            for (relPath, var doc) in library.documents {
                guard doc.documentID == DocumentID(libraryID: library.libraryID, relativePath: relPath) else {
                    throw RevisionReviewStoreError.corruptedStateFile(path: storeFileURL.path, underlyingDescription: "Document identity mismatch.")
                }
                if let observed = doc.lastObservedAuthority, !observed.isValidRevision {
                    throw RevisionReviewStoreError.corruptedStateFile(
                        path: storeFileURL.path,
                        underlyingDescription: "Invalid persisted observed revision for \(relPath)."
                    )
                }
                if let approval = doc.approval, !approval.authority.isValidRevision {
                    throw RevisionReviewStoreError.corruptedStateFile(
                        path: storeFileURL.path,
                        underlyingDescription: "Invalid persisted approval revision for \(relPath)."
                    )
                }
                if var baseline = doc.baseline {
                    if !baseline.authority.isValidRevision {
                        throw RevisionReviewStoreError.corruptedStateFile(
                            path: storeFileURL.path,
                            underlyingDescription: "Invalid persisted baseline revision for \(relPath)."
                        )
                    }
                    guard reconcileSnapshots, let snapshot = baseline.snapshot else { continue }
                    let failure: PersistedSnapshotUnavailableReason
                    if !Self.isCanonicalSnapshotFileName(snapshot.fileName)
                        || !(0...Self.maxSnapshotFileBytes).contains(snapshot.byteCount)
                        || !DocumentRevisionHasher.isValidRevision(snapshot.contentSHA256) {
                        failure = .corruptedSnapshot
                    } else if let snapshotsDirFD {
                        switch AppStateFileStorage.inspectRegularFile(inDirectoryFD: snapshotsDirFD, name: snapshot.fileName) {
                        case .regularFile(let stat) where stat.size == Int64(snapshot.byteCount):
                            guard referencedFiles.insert(snapshot.fileName).inserted else {
                                throw RevisionReviewStoreError.corruptedStateFile(path: storeFileURL.path, underlyingDescription: "Duplicate snapshot reference.")
                            }
                            continue
                        case .missing: failure = .missingFromStorage
                        case .regularFile, .invalidOrSymlink: failure = .corruptedSnapshot
                        }
                    } else {
                        failure = .missingFromStorage
                    }
                    baseline.snapshot = nil
                    baseline.snapshotUnavailableReason = failure
                    doc.baseline = baseline
                    library.documents[relPath] = doc
                    changed = true
                }
            }
            if changed {
                decoded.libraries[libKey] = library
            }
        }

        if mode == .open, let snapshotsDirFD {
            pruneOrphanSnapshots(inSnapshotsDirFD: snapshotsDirFD, keeping: referencedFiles)
        }
        return decoded
    }

    private func openOrCreateStorageDirectoryFD() throws -> Int32 {
        guard let baseFD = try openBaseDirectory(createIfMissing: true) else {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "open state directory",
                path: stateDirectoryURL.path,
                underlyingDescription: "State directory could not be opened."
            )
        }
        defer { _ = Darwin.close(baseFD) }

        guard let storageDirFD = try openChildDirectory(
            parentFD: baseFD,
            name: Self.storageDirectoryName,
            fullPath: storageDirectoryURL.path,
            createIfMissing: true
        ) else {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "create storage directory",
                path: storageDirectoryURL.path,
                underlyingDescription: "Revision review storage directory could not be opened."
            )
        }
        return storageDirFD
    }

    func saveState(_ store: PersistedRevisionReviewStore) throws {
        let storageDirFD = try openOrCreateStorageDirectoryFD()
        defer { _ = Darwin.close(storageDirFD) }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        let data: Data
        do {
            data = try encoder.encode(store)
        } catch {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "encode state",
                path: storeFileURL.path,
                underlyingDescription: error.localizedDescription
            )
        }

        guard data.count <= Self.maxStateFileBytes else {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "write state",
                path: storeFileURL.path,
                underlyingDescription: "Encoded revision review state (\(data.count) bytes) exceeds the maximum size limit of \(Self.maxStateFileBytes) bytes."
            )
        }

        do {
            try AppStateFileStorage.writeAtomically(
                data: data,
                inDirectoryFD: storageDirFD,
                targetName: Self.stateFileName,
                targetPath: storeFileURL.path,
                noClobber: false,
                operation: "write state"
            )
        } catch let error as AppStateFileStorageError {
            throw mapStorageError(error, defaultOperation: "write state")
        }
    }

    func writeSnapshotText(_ text: String) throws -> (fileName: String, byteCount: Int, contentSHA256: String) {
        let storageDirFD = try openOrCreateStorageDirectoryFD()
        defer { _ = Darwin.close(storageDirFD) }

        guard let snapshotsDirFD = try openChildDirectory(
            parentFD: storageDirFD,
            name: Self.snapshotsDirectoryName,
            fullPath: snapshotsDirectoryURL.path,
            createIfMissing: true
        ) else {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "create snapshots directory",
                path: snapshotsDirectoryURL.path,
                underlyingDescription: "Revision review snapshots directory could not be opened."
            )
        }
        defer { _ = Darwin.close(snapshotsDirFD) }

        let fileName = "\(UUID().uuidString).utf8"
        let targetPath = snapshotsDirectoryURL.appendingPathComponent(fileName, isDirectory: false).path
        let data = Data(text.utf8)
        let contentSHA256 = DocumentRevisionHasher.sha256Hex(data: data)

        do {
            try AppStateFileStorage.writeAtomically(
                data: data,
                inDirectoryFD: snapshotsDirFD,
                targetName: fileName,
                targetPath: targetPath,
                noClobber: true,
                operation: "write snapshot"
            )
        } catch let error as AppStateFileStorageError {
            throw mapStorageError(error, defaultOperation: "write snapshot")
        }

        return (fileName: fileName, byteCount: data.count, contentSHA256: contentSHA256)
    }

    func readVerifiedSnapshotText(_ snapshot: PersistedBaselineSnapshot) -> Result<String, SnapshotReadFailure> {
        readVerifiedSnapshotText(
            fileName: snapshot.fileName,
            expectedSHA256: snapshot.contentSHA256,
            maxBytes: snapshot.byteCount,
            expectedBytes: snapshot.byteCount
        )
    }

    func readVerifiedSnapshotText(
        fileName: String,
        expectedSHA256: String,
        maxBytes: Int = RevisionReviewStorageEngine.maxSnapshotFileBytes,
        expectedBytes: Int? = nil
    ) -> Result<String, SnapshotReadFailure> {
        guard Self.isCanonicalSnapshotFileName(fileName) else {
            return .failure(.corrupted)
        }

        switch openExistingSnapshotsDirectory() {
        case .missing:
            return .failure(.missing)
        case .rejected:
            return .failure(.corrupted)
        case .opened(let snapshotsDirFD):
            defer { _ = Darwin.close(snapshotsDirFD) }
            let targetPath = snapshotsDirectoryURL.appendingPathComponent(fileName, isDirectory: false).path
            do {
                guard let result = try AppStateFileStorage.readBoundedRegularFile(
                    inDirectoryFD: snapshotsDirFD,
                    name: fileName,
                    fullPath: targetPath,
                    maxBytes: maxBytes
                ) else {
                    return .failure(.missing)
                }

                if let expectedBytes, result.data.count != expectedBytes {
                    return .failure(.corrupted)
                }
                let actualSHA256 = DocumentRevisionHasher.sha256Hex(data: result.data)
                guard actualSHA256 == expectedSHA256 else {
                    return .failure(.corrupted)
                }

                guard let text = String(data: result.data, encoding: .utf8) else {
                    return .failure(.corrupted)
                }
                return .success(text)
            } catch {
                return .failure(.corrupted)
            }
        }
    }

    func deleteSnapshotFiles(_ fileNames: [String]) {
        let canonicalNames = fileNames.filter(Self.isCanonicalSnapshotFileName)
        guard !canonicalNames.isEmpty else {
            return
        }
        guard case .opened(let snapshotsDirFD) = openExistingSnapshotsDirectory() else {
            return
        }
        defer { _ = Darwin.close(snapshotsDirFD) }

        for fileName in canonicalNames {
            AppStateFileStorage.unlinkRegularFile(named: fileName, inDirectoryFD: snapshotsDirFD)
        }
    }

    func pruneOrphanSnapshots(keeping referencedFileNames: Set<String>) {
        guard case .opened(let snapshotsDirFD) = openExistingSnapshotsDirectory() else {
            return
        }
        defer { _ = Darwin.close(snapshotsDirFD) }

        pruneOrphanSnapshots(inSnapshotsDirFD: snapshotsDirFD, keeping: referencedFileNames)
    }

    // MARK: - Pinned Directory & Cleanup Helpers

    private func openBaseDirectory(createIfMissing: Bool) throws -> Int32? {
        do {
            return try AppStateFileStorage.openBaseDirectory(
                at: stateDirectoryURL,
                createIfMissing: createIfMissing
            )
        } catch let error as AppStateFileStorageError {
            throw mapStorageError(error, defaultOperation: "open state directory")
        }
    }

    private func openChildDirectory(
        parentFD: Int32,
        name: String,
        fullPath: String,
        createIfMissing: Bool
    ) throws -> Int32? {
        do {
            return try AppStateFileStorage.openChildDirectory(
                parentFD: parentFD,
                name: name,
                fullPath: fullPath,
                createIfMissing: createIfMissing
            )
        } catch let error as AppStateFileStorageError {
            throw mapStorageError(error, defaultOperation: "open directory")
        }
    }

    private func openExistingSnapshotsDirectory() -> PinnedDirectoryLookup {
        AppStateFileStorage.openExistingDirectoryChain(
            baseURL: stateDirectoryURL,
            childNames: [Self.storageDirectoryName, Self.snapshotsDirectoryName]
        )
    }

    private func pruneOrphanSnapshots(
        inSnapshotsDirFD snapshotsDirFD: Int32,
        keeping referencedFileNames: Set<String>
    ) {
        let candidates = AppStateFileStorage.listRegularFileCandidates(
            inDirectoryFD: snapshotsDirFD
        ) { name in
            if Self.isCanonicalSnapshotFileName(name) {
                return !referencedFileNames.contains(name)
            }
            return Self.isCanonicalSnapshotTempFileName(name)
        }

        for fileName in candidates {
            AppStateFileStorage.unlinkRegularFile(named: fileName, inDirectoryFD: snapshotsDirFD)
        }
    }

    private func sweepStaleStateTempFiles(inStorageDirFD storageDirFD: Int32) {
        let candidates = AppStateFileStorage.listRegularFileCandidates(
            inDirectoryFD: storageDirFD,
            matching: Self.isCanonicalStateTempFileName
        )
        for fileName in candidates {
            AppStateFileStorage.unlinkRegularFile(named: fileName, inDirectoryFD: storageDirFD)
        }
    }

    private func mapStateReadError(_ error: AppStateFileStorageError) -> RevisionReviewStoreError {
        switch error {
        case .symlinkRefused(let path):
            return .corruptedStateFile(
                path: path,
                underlyingDescription: "Revision review state path is a symbolic link."
            )
        case .notRegularFile(let path):
            return .corruptedStateFile(
                path: path,
                underlyingDescription: "Revision review state path is not a regular file."
            )
        case .exceedsLimit(let path, let maxBytes):
            return .corruptedStateFile(
                path: path,
                underlyingDescription: "Revision review state file exceeds the maximum size limit of \(maxBytes) bytes."
            )
        case .ioFailure(_, let path, _, let detail):
            return .storageIOFailure(
                operation: "read state",
                path: path,
                underlyingDescription: detail
            )
        }
    }

    private func mapStorageError(
        _ error: AppStateFileStorageError,
        defaultOperation: String
    ) -> RevisionReviewStoreError {
        switch error {
        case .symlinkRefused(let path):
            return .storageIOFailure(
                operation: defaultOperation,
                path: path,
                underlyingDescription: "Refused to follow symbolic link at app-owned storage directory."
            )
        case .notRegularFile(let path):
            return .storageIOFailure(
                operation: defaultOperation,
                path: path,
                underlyingDescription: "Target path is a symbolic link or not a regular file."
            )
        case .exceedsLimit(let path, let maxBytes):
            return .storageIOFailure(
                operation: defaultOperation,
                path: path,
                underlyingDescription: "File exceeds maximum size limit of \(maxBytes) bytes."
            )
        case .ioFailure(let operation, let path, _, let detail):
            return .storageIOFailure(
                operation: operation,
                path: path,
                underlyingDescription: detail
            )
        }
    }
}
