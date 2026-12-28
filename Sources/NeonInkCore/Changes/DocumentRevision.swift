import CryptoKit
import Darwin
import Foundation

/// Extra evidence for reusing a content revision. Date alone loses sub-microsecond
/// precision, and an in-place edit can restore both the original size and mtime.
struct DocumentFileVersion: Codable, Hashable, Sendable {
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let inodeGeneration: UInt32
    let writeGeneration: UInt32?

    var modifiedAt: Date {
        Date(timeIntervalSince1970: Double(modifiedSeconds) + Double(modifiedNanoseconds) / 1_000_000_000)
    }

    var hasWriteGeneration: Bool { (writeGeneration ?? 0) != 0 }
}

/// All fields come from the same open regular file, including the data write counter.
struct DocumentFileStat: Equatable {
    let identity: FilesystemIdentity
    let fileSize: Int64
    let version: DocumentFileVersion

    init(_ st: stat, writeGeneration: UInt32?) {
        identity = FilesystemIdentity(systemNumber: UInt64(bitPattern: Int64(st.st_dev)), fileNumber: UInt64(st.st_ino))
        fileSize = Int64(st.st_size)
        version = DocumentFileVersion(
            modifiedSeconds: st.st_mtimespec.tv_sec,
            modifiedNanoseconds: st.st_mtimespec.tv_nsec,
            inodeGeneration: st.st_gen,
            writeGeneration: writeGeneration
        )
    }

    static func read(
        _ fd: Int32,
        generation: (Int32) -> UInt32? = PinnedFileAccess.dataWriteGenerationCount
    ) -> Self? {
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Self(st, writeGeneration: generation(fd))
    }

    /// The file at `url`, or nil when an in-place edit could go unnoticed. Pass `data` to also
    /// require that the file holds exactly those bytes.
    static func verifiable(at url: URL, holding data: Data? = nil) -> Self? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        guard let file = read(fd), file.version.hasWriteGeneration else { return nil }
        guard let data else { return file }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let bytes = try? handle.readToEnd(), bytes == data, read(fd) == file else { return nil }
        return file
    }

    func matches(_ document: DocumentSnapshot) -> Bool {
        identity == document.filesystemIdentity && fileSize == document.item.fileSize && version == document.fileVersion
    }
}

/// Lightweight, Codable revision and filesystem-identity record for a single document.
/// Integration can persist these outside user libraries and feed them back into `LibraryBaseline`
/// for cold-start reconciliation on launch.
public struct DocumentRevisionMetadata: Hashable, Codable, Sendable {
    public let documentID: DocumentID
    /// Stable lowercase 64-character SHA-256 hex digest of the raw file bytes.
    public let revision: String
    public let filesystemIdentity: FilesystemIdentity?
    public let fileSize: Int64
    public let modifiedAt: Date?
    var fileVersion: DocumentFileVersion?

    public init(
        documentID: DocumentID,
        revision: String,
        filesystemIdentity: FilesystemIdentity? = nil,
        fileSize: Int64 = 0,
        modifiedAt: Date? = nil
    ) {
        self.documentID = documentID
        self.revision = revision
        self.filesystemIdentity = filesystemIdentity
        self.fileSize = fileSize
        self.modifiedAt = modifiedAt
    }

    private enum CodingKeys: String, CodingKey {
        case documentID
        case revision
        case systemNumber
        case fileNumber
        case fileSize
        case modifiedAt
        case fileVersion
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.documentID = try container.decode(DocumentID.self, forKey: .documentID)
        self.revision = try container.decode(String.self, forKey: .revision)
        let systemNumber = try container.decodeIfPresent(UInt64.self, forKey: .systemNumber)
        let fileNumber = try container.decodeIfPresent(UInt64.self, forKey: .fileNumber)
        if let systemNumber, let fileNumber {
            self.filesystemIdentity = FilesystemIdentity(systemNumber: systemNumber, fileNumber: fileNumber)
        } else {
            self.filesystemIdentity = nil
        }
        self.fileSize = try container.decodeIfPresent(Int64.self, forKey: .fileSize) ?? 0
        self.modifiedAt = try container.decodeIfPresent(Date.self, forKey: .modifiedAt)
        // An old or incomplete cache entry only costs a rehash, never the whole workspace.
        self.fileVersion = try? container.decodeIfPresent(DocumentFileVersion.self, forKey: .fileVersion)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(documentID, forKey: .documentID)
        try container.encode(revision, forKey: .revision)
        if let identity = filesystemIdentity {
            try container.encode(identity.systemNumber, forKey: .systemNumber)
            try container.encode(identity.fileNumber, forKey: .fileNumber)
        }
        try container.encode(fileSize, forKey: .fileSize)
        try container.encodeIfPresent(modifiedAt, forKey: .modifiedAt)
        try container.encodeIfPresent(fileVersion, forKey: .fileVersion)
    }
}

/// Complete point-in-time discovery record for a single document inside a library.
public struct DocumentSnapshot: Hashable, Identifiable, Sendable {
    public let item: DocumentItem
    /// Stable lowercase 64-character SHA-256 hex digest of the raw file bytes.
    public let revision: String
    public let filesystemIdentity: FilesystemIdentity?
    /// Provider status observed during this scan, even on a revision cache hit.
    var isUbiquitous = false
    /// Only set for a stable read or validated cache hit.
    var fileVersion: DocumentFileVersion?

    public var id: DocumentID { item.id }

    public var metadata: DocumentRevisionMetadata {
        var result = DocumentRevisionMetadata(
            documentID: item.id,
            revision: revision,
            filesystemIdentity: filesystemIdentity,
            fileSize: item.fileSize,
            modifiedAt: item.modifiedAt
        )
        if fileVersion?.hasWriteGeneration == true { result.fileVersion = fileVersion }
        return result
    }

    public init(
        item: DocumentItem,
        revision: String,
        filesystemIdentity: FilesystemIdentity?
    ) {
        self.item = item
        self.revision = revision
        self.filesystemIdentity = filesystemIdentity
    }
}

/// Point-in-time snapshot of all discovered documents in a library, keyed by `DocumentID`.
public struct LibrarySnapshot: Equatable, Sendable {
    /// Process-local evidence. Keep only the previous tokens, never a chain of snapshots
    /// or identity tables. A synthetic snapshot cannot supply a scanner generation.
    final class Generation: Sendable {}

    private var scan: LibrarySnapshotScanner.VerifiedScan?
    var scanGeneration: Generation? { scan?.generation }
    var inventoryGeneration: Generation? { scan?.inventoryGeneration }
    var identityCounts: [FilesystemIdentity: Int]? { scan?.identityCounts }

    /// Only the candidate files were visited since the last discovery.
    var hasInheritedInventory: Bool { scan?.predecessor != nil }

    mutating func finishScan(_ verified: LibrarySnapshotScanner.VerifiedScan) {
        scan = verified
    }

    func replacementIDs(from previous: Self) -> Set<DocumentID>? {
        // The monitor can have confirmed one or more silent echoes since the
        // last event. Accept its exact input or that exact published inventory.
        guard let scan, let prior = previous.scanGeneration,
              prior === scan.predecessor || prior === scan.publishedPredecessor else { return nil }
        return scan.replacementIDs
    }

    /// Discovery evidence is a cache, independent of snapshot value equality.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.scanStartedAt == rhs.scanStartedAt && lhs.capturedAt == rhs.capturedAt && lhs.hasSameInventory(as: rhs)
    }

    private func hasSameInventory(as other: Self) -> Bool {
        libraryID == other.libraryID && rootPath == other.rootPath &&
            scannedRootIdentity == other.scannedRootIdentity && scannedExclusions == other.scannedExclusions &&
            documents == other.documents && folders == other.folders &&
            cloudDocuments == other.cloudDocuments && isICloudDrive == other.isICloudDrive &&
            unavailableDocuments == other.unavailableDocuments && unlistedFolders == other.unlistedFolders &&
            folderIdentities == other.folderIdentities && pendingPaths == other.pendingPaths
    }

    /// Keep the last published generation across silent scans while giving each
    /// result its own token. Only full discovery needs to compare the inventory.
    mutating func prepareForPublication(after previous: Self, changes: LibraryReconciliation) -> Bool {
        if changes.hasChanges || !changes.modificationDateChanged.isEmpty || !changes.availabilityChanged.isEmpty { return true }
        guard scan != nil || previous.scan != nil else { return !hasSameItemInventory(as: previous) }
        guard let published = previous.inventoryGeneration, scan != nil else { return true }
        if changes.verifiedReplacementIDs(from: previous, to: self) != nil {
            // A new inode or write counter still matters to the checkpoint.
            return inventoryGeneration !== published
        }
        guard scan?.predecessor == nil, hasSameInventory(as: previous) else { return true }
        scan?.inventoryGeneration = published
        return false
    }

    /// Ordering for in-process delivery only. Standalone scans and persisted baselines have no session.
    public internal(set) var monitorVersion: LibraryChangeVersion?
    /// Captured by the monitor after matching the registration and the scanner's pinned directory.
    var verifiedRootIdentity: LibraryRootIdentity?
    /// The subscriber may know more about an unavailable folder than the monitor did.
    var hasSubscriberCloudHistory = false
    /// Identity of the directory pinned during discovery. Synthetic snapshots may omit it.
    public let scannedRootIdentity: FilesystemIdentity?
    /// Visible directory paths, including those without supported documents.
    public internal(set) var folders: Set<String> = [] { didSet { scan = nil } }
    /// Only a completed filesystem scan can supply the inventory used for search.
    var scannedExclusions: [String]? { didSet { scan = nil } }
    public let libraryID: UUID
    public let rootPath: String
    /// Discovery can overlap a move that completes before capturedAt.
    package let scanStartedAt: Date
    public let capturedAt: Date
    public let documents: [DocumentID: DocumentSnapshot]
    /// Name-only inventory. No revision until downloaded.
    public internal(set) var cloudDocuments: [DocumentID: DocumentItem] = [:] { didSet { scan = nil } }
    public internal(set) var isICloudDrive = false { didSet { scan = nil } }
    var unavailableDocuments: [DocumentID: DocumentItem] = [:] { didSet { scan = nil } }
    /// Paths whose children could not be enumerated. The empty path means the library root.
    package internal(set) var unlistedFolders: Set<String> = [] { didSet { scan = nil } }
    var folderIdentities: [String: CloudFileIdentity] = [:] { didSet { scan = nil } }
    var pendingPaths: [String: LibraryBaseline.PendingEntry] = [:] { didSet { scan = nil } }

    package func isAwaitingContent(_ id: DocumentID) -> Bool {
        id.libraryID == libraryID && pendingPaths[id.relativePath] != nil
    }

    /// Whether the scan couldn’t list a folder that would hold this file, so its absence proves nothing.
    package func isInsideUnlistedFolder(_ id: DocumentID) -> Bool {
        id.libraryID == libraryID && unlistedFolders.contains {
            $0.isEmpty || LibraryFileSystem.pathSuffix(id.relativePath, afterFolderPrefix: $0 + "/") != nil
        }
    }

    /// A file may have left its parent before the parent moved or was offloaded.
    /// Let the file's own identity resolve that move, even if its old name was reused.
    private func unobservedChildren(from prior: LibraryBaseline) -> Set<String> {
        // A surviving hard link at its original path isn't evidence of a move.
        var arrivals = Set<FilesystemIdentity>()
        for (id, document) in documents {
            if let identity = document.filesystemIdentity, prior.documents[id]?.filesystemIdentity != identity {
                arrivals.insert(identity)
            }
        }
        arrivals.formUnion(pendingPaths.values.compactMap { $0.identity?.filesystemIdentity })
        var paths = Set<String>()
        for (path, entry) in prior.pendingPaths {
            if let identity = entry.lastKnownIdentity, arrivals.contains(identity) { continue }
            paths.insert(path)
        }
        if !unlistedFolders.isEmpty {
            for (id, document) in prior.documents where documents[id] == nil {
                if let identity = document.filesystemIdentity, arrivals.contains(identity) { continue }
                paths.insert(id.relativePath)
            }
        }
        return paths
    }

    mutating func rememberCloudHistory(from prior: LibraryBaseline) {
        guard prior.libraryID == libraryID else { return }
        // Descendants of an offloaded directory are unknown, not deleted. Do not display stale names.
        if !unlistedFolders.isEmpty {
            let paths = unobservedChildren(from: prior)
            for folder in unlistedFolders {
                let previousFolder = folderIdentities[folder].flatMap { identity in
                    prior.unlistedIdentities.first { $0.value == identity && !folders.contains($0.key) }?.key
                } ?? folder
                for path in paths {
                    let prefix = previousFolder.isEmpty ? "" : previousFolder + "/"
                    guard let suffix = LibraryFileSystem.pathSuffix(path, afterFolderPrefix: prefix) else { continue }
                    let destination = folder.isEmpty ? path : folder + "/" + suffix
                    let id = DocumentID(libraryID: libraryID, relativePath: destination)
                    guard documents[id] == nil, pendingPaths[destination] == nil else { continue }
                    guard !LibraryFileSystem.isPathExcluded(relativePath: destination, exclusions: scannedExclusions ?? []) else { continue }
                    pendingPaths[destination] = LibraryBaseline.PendingEntry()
                }
            }
        }
        let sources = pendingRenames(from: prior).moves.reduce(into: [DocumentID: DocumentID]()) { $0[$1.value] = $1.key }
        for path in pendingPaths.keys {
            let id = DocumentID(libraryID: libraryID, relativePath: path)
            let source = sources[id] ?? id
            let file = prior.documents[source]
            let pending = prior.pendingPaths[source.relativePath]
            pendingPaths[path]?.lastRevision = file?.revision ?? pending?.lastRevision
            if cloudDocuments[id] == nil, unavailableDocuments[id] == nil {
                // An unlisted child has no current identity. Preserve the last
                // observation so a later listing can contradict a folder move.
                let known = file?.filesystemIdentity ?? pending?.lastKnownIdentity
                pendingPaths[path]?.lastSystemNumber = known?.systemNumber
                pendingPaths[path]?.lastFileNumber = known?.fileNumber
            }
        }
    }

    func listedFolderMoves(from prior: LibraryBaseline) -> [String: String] {
        guard !prior.unlistedIdentities.isEmpty else { return [:] }
        var moves: [String: String] = [:]
        for (old, identity) in prior.unlistedIdentities where !folders.contains(old) {
            if let new = folderIdentities.first(where: { $0.value == identity })?.key {
                moves[old] = new
            }
        }
        return moves
    }

    func pendingRenames(from prior: LibraryBaseline) -> (moves: [DocumentID: DocumentID], identityTargets: Set<DocumentID>) {
        // Re-derive moves from this particular predecessor. A stored move into an
        // unlisted folder could name the wrong source after a delivery gap.
        var renames: [DocumentID: DocumentID] = [:]
        let moves = listedFolderMoves(from: prior)
        func destination(of path: String, from old: String, to new: String) -> DocumentID? {
            guard let suffix = LibraryFileSystem.pathSuffix(path, afterFolderPrefix: old + "/") else { return nil }
            return DocumentID(libraryID: libraryID, relativePath: new + "/" + suffix)
        }
        let paths = moves.isEmpty ? [] : unobservedChildren(from: prior)
        for (old, new) in moves {
            for path in paths {
                // A subscriber can miss both the offload and the folder move.
                guard unlistedFolders.contains(new) || prior.pendingPaths[path] != nil else { continue }
                guard let target = destination(of: path, from: old, to: new) else { continue }
                guard prior.documents[target] == nil, prior.pendingPaths[target.relativePath] == nil,
                      documents[target] != nil || isAwaitingContent(target) else { continue }
                renames[DocumentID(libraryID: libraryID, relativePath: path)] = target
            }
        }
        guard prior.pendingPaths.keys.contains(where: { pendingPaths[$0] == nil }) ||
            pendingPaths.keys.contains(where: { prior.pendingPaths[$0] == nil }) else { return (renames, []) }
        // Match across a move and a simultaneous download or eviction. Require unique
        // identity on both sides, and matching creation dates when both are offloaded.
        var old = prior.documents.compactMapValues(\.filesystemIdentity)
        var new = documents.compactMapValues(\.filesystemIdentity)
        for (path, entry) in prior.pendingPaths {
            old[DocumentID(libraryID: libraryID, relativePath: path)] = entry.lastKnownIdentity
        }
        for (path, entry) in pendingPaths {
            new[DocumentID(libraryID: libraryID, relativePath: path)] = entry.identity?.filesystemIdentity
        }
        let sources = Dictionary(grouping: old, by: \.value)
        let destinations = Dictionary(grouping: new, by: \.value)
        var identityTargets: Set<DocumentID> = []
        for (identity, ids) in sources where ids.count == 1 {
            guard let source = ids.first?.key, let targets = destinations[identity], targets.count == 1,
                  let target = targets.first?.key, source.format == target.format,
                  documents[source] == nil, pendingPaths[source.relativePath] == nil,
                  prior.documents[target] == nil, prior.pendingPaths[target.relativePath] == nil else { continue }
            let before = prior.pendingPaths[source.relativePath]
            let after = pendingPaths[target.relativePath]?.identity
            guard before != nil || after != nil else { continue }
            if let placeholder = before?.identity, let after, placeholder != after { continue }
            if let before, before.identity == nil {
                // An older inode alone can't prove ownership after an unlisted
                // interval. Require the same revision or a verified parent move.
                let sameRevision = before.lastRevision.map { documents[target]?.revision == $0 } == true
                guard sameRevision || moves.contains(where: { destination(of: source.relativePath, from: $0.key, to: $0.value) == target }) else { continue }
            }
            renames[source] = target
            identityTargets.insert(target)
        }
        return (renames, identityTargets)
    }

    public init(
        libraryID: UUID,
        rootPath: String,
        capturedAt: Date = Date(),
        scanStartedAt: Date? = nil,
        documents: [DocumentID: DocumentSnapshot],
        scannedRootIdentity: FilesystemIdentity? = nil
    ) {
        self.scannedRootIdentity = scannedRootIdentity
        self.libraryID = libraryID
        self.rootPath = rootPath
        self.scanStartedAt = scanStartedAt ?? capturedAt
        self.capturedAt = capturedAt
        self.documents = documents
    }

    /// Deterministically sorted list of discovered `DocumentItem`s, matching `LibraryFileSystem.scanLibrary` order.
    public var sortedItems: [DocumentItem] {
        (documents.values.map(\.item) + cloudDocuments.values + unavailableDocuments.values)
            .sorted { Self.pathPrecedes($0.relativePath, $1.relativePath) }
    }

    /// Synthetic snapshots can omit the scope. A scan of an older scope cannot
    /// establish the current catalog after a change to library exclusions.
    package func matchesExclusions(_ exclusions: [String]) -> Bool {
        scannedExclusions == nil || LibraryFileSystem.sameExclusions(scannedExclusions, exclusions)
    }

    /// Keep binary searches of the published catalog in lockstep with full discovery.
    package static func pathPrecedes(_ lhs: String, _ rhs: String) -> Bool {
        let comparison = lhs.localizedStandardCompare(rhs)
        return comparison == .orderedSame ? lhs < rhs : comparison == .orderedAscending
    }

    /// Lightweight metadata map suitable for reconciliation or persistence.
    public var revisionMetadata: [DocumentID: DocumentRevisionMetadata] {
        documents.mapValues(\.metadata)
    }

    /// Converts this snapshot into a `LibraryBaseline` ready for persistence and future cold starts.
    public var baseline: LibraryBaseline {
        LibraryBaseline(snapshot: self)
    }
}

/// Persisted cold-start metadata for a single library.
/// Encodes documents as a deterministically sorted array for clean JSON/SQLite portability.
public struct LibraryBaseline: Equatable, Codable, Sendable {
    public let libraryID: UUID
    public private(set) var documents: [DocumentID: DocumentRevisionMetadata]
    struct PendingEntry: Codable, Equatable, Sendable {
        var lastRevision: String?
        var identity: CloudFileIdentity?
        var lastSystemNumber: UInt64?
        var lastFileNumber: UInt64?

        var lastKnownIdentity: FilesystemIdentity? {
            if let identity { return identity.filesystemIdentity }
            guard let lastSystemNumber, let lastFileNumber else { return nil }
            return FilesystemIdentity(systemNumber: lastSystemNumber, fileNumber: lastFileNumber)
        }
    }

    /// A cloud eviction retains the last verified revision until the file returns.
    package func lastRevision(of id: DocumentID) -> String? {
        guard id.libraryID == libraryID else { return nil }
        return documents[id]?.revision ?? pendingPaths[id.relativePath]?.lastRevision
    }

    private(set) var pendingPaths: [String: PendingEntry] = [:]
    private(set) var unlistedFolders: Set<String> = []
    private(set) var unlistedIdentities: [String: CloudFileIdentity] = [:]

    public init(libraryID: UUID, metadata: [DocumentRevisionMetadata]) {
        self.libraryID = libraryID
        var map: [DocumentID: DocumentRevisionMetadata] = [:]
        map.reserveCapacity(metadata.count)
        for entry in metadata where entry.documentID.libraryID == libraryID {
            map[entry.documentID] = entry
        }
        self.documents = map
    }

    public init(snapshot: LibrarySnapshot) {
        self.libraryID = snapshot.libraryID
        self.documents = snapshot.revisionMetadata
        pendingPaths = snapshot.pendingPaths
        unlistedFolders = snapshot.unlistedFolders
        unlistedIdentities = snapshot.folderIdentities.filter { snapshot.unlistedFolders.contains($0.key) }
    }

    /// Placeholder history lives with the checkpoint header, separate from local file rows.
    struct Availability: Codable, Equatable, Sendable {
        var pendingPaths: [String: PendingEntry]
        let unlistedFolders: Set<String>
        let unlistedIdentities: [String: CloudFileIdentity]

        init(_ baseline: LibraryBaseline) {
            pendingPaths = baseline.pendingPaths
            unlistedFolders = baseline.unlistedFolders
            unlistedIdentities = baseline.unlistedIdentities
        }
    }

    init(libraryID: UUID, documents: [DocumentID: DocumentRevisionMetadata], availability: Availability) {
        self.libraryID = libraryID
        self.documents = documents
        pendingPaths = availability.pendingPaths
        unlistedFolders = availability.unlistedFolders
        unlistedIdentities = availability.unlistedIdentities
    }

    /// A live predecessor can identify a folder that moved and became unavailable
    /// between deliveries. Keep this additional evidence out of saved baselines.
    init(reconciling previous: LibrarySnapshot, with current: LibrarySnapshot) {
        self.init(snapshot: previous)
        guard !current.unlistedFolders.isEmpty else { return }
        let deferred = Set(current.unlistedFolders.compactMap { current.folderIdentities[$0] })
        for (path, identity) in previous.folderIdentities where deferred.contains(identity) {
            unlistedIdentities[path] = identity
        }
    }

    /// A verified same-path batch cannot change cloud history or membership. Mutate
    /// one copy of the map for the whole batch, retaining unchanged file evidence.
    package mutating func applyReplacements(from snapshot: LibrarySnapshot, ids: Set<DocumentID>) {
        for id in ids {
            if let metadata = snapshot.documents[id]?.metadata, documents[id] != metadata {
                documents[id] = metadata
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case libraryID
        case documents
        case pendingPaths
        case unlistedFolders
        case unlistedIdentities
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let libraryID = try container.decode(UUID.self, forKey: .libraryID)
        let list = try container.decode([DocumentRevisionMetadata].self, forKey: .documents)
        self.init(libraryID: libraryID, metadata: list)
        unlistedIdentities = try container.decodeIfPresent([String: CloudFileIdentity].self, forKey: .unlistedIdentities) ?? [:]
        unlistedFolders = try container.decodeIfPresent(Set<String>.self, forKey: .unlistedFolders) ?? Set(unlistedIdentities.keys)
        pendingPaths = try container.decodeIfPresent([String: PendingEntry].self, forKey: .pendingPaths) ?? [:]
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(libraryID, forKey: .libraryID)
        let sorted = documents.values.sorted { $0.documentID.relativePath < $1.documentID.relativePath }
        try container.encode(sorted, forKey: .documents)
        if !unlistedFolders.isEmpty { try container.encode(unlistedFolders.sorted(), forKey: .unlistedFolders) }
        if !unlistedIdentities.isEmpty { try container.encode(unlistedIdentities, forKey: .unlistedIdentities) }
        if !pendingPaths.isEmpty { try container.encode(pendingPaths, forKey: .pendingPaths) }
    }
}

/// Strict UTF-8 byte validation shared across editing and revision services.
public enum UTF8Validation {
    /// Returns `true` when `data` contains strictly valid UTF-8 bytes without allocating
    /// a `String` copy or performing lossy `U+FFFD` replacement.
    public static func isValid(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else {
                return true
            }
            var iterator = UnsafeBufferPointer(start: bytes, count: raw.count).makeIterator()
            var decoder = UTF8()
            while true {
                switch decoder.decode(&iterator) {
                case .scalarValue:
                    continue
                case .emptyInput:
                    return true
                case .error:
                    return false
                }
            }
        }
    }
}

public extension DocumentRevisionHasher {
    /// Opens `url` safely without following a leaf symlink (`O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`),
    /// verifies via `fstat` that the open descriptor refers to a regular file, and streams its bytes
    /// in bounded chunks to compute a lowercase SHA-256 hex digest.
    /// Checks `Task.isCancelled` between chunks and throws `LibraryScanError.cancelled` when cancelled.
    static func sha256Hex(
        ofFileAt url: URL,
        chunkSize: Int = defaultChunkSize
    ) throws -> String {
        if Task.isCancelled {
            throw LibraryScanError.cancelled
        }

        let fd = LocalFileAccess.openat(AT_FDCWD, url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            let err = errno
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        if Darwin.fstat(fd, &st) != 0 {
            let err = errno
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            let code: Int32 = (st.st_mode & S_IFMT) == S_IFDIR ? EISDIR : EINVAL
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }

        return try sha256Hex(fileDescriptor: fd, chunkSize: chunkSize)
    }

    /// Streams raw bytes from an already-open regular-file descriptor in bounded chunks and computes
    /// their lowercase SHA-256 hex digest. The caller retains ownership of `fileDescriptor`.
    /// Checks `Task.isCancelled` between chunks and throws `LibraryScanError.cancelled` when cancelled.
    static func sha256Hex(
        fileDescriptor: Int32,
        chunkSize: Int = defaultChunkSize
    ) throws -> String {
        try sha256Hex(fileDescriptor: fileDescriptor, chunkSize: chunkSize, maxBytes: Int.max)
    }

    /// Bound work even when a file grows during a read. The caller retains the descriptor.
    internal static func sha256Hex(fileDescriptor: Int32, chunkSize: Int = defaultChunkSize, maxBytes: Int) throws -> String {
        try LocalFileAccess.withContents(of: fileDescriptor, or: POSIXError(.EIO)) {
            try hashLocalFile(fileDescriptor, chunkSize: chunkSize, maxBytes: maxBytes)
        }
    }

    private static func hashLocalFile(_ fileDescriptor: Int32, chunkSize: Int, maxBytes: Int) throws -> String {
        var remaining = maxBytes
        if Task.isCancelled {
            throw LibraryScanError.cancelled
        }

        let boundedChunkSize = max(1024, chunkSize)
        var buffer = [UInt8](repeating: 0, count: boundedChunkSize)
        var hasher = SHA256()

        while true {
            if Task.isCancelled {
                throw LibraryScanError.cancelled
            }
            let readOutcome = buffer.withUnsafeMutableBytes { rawBuffer -> (bytesRead: Int, errorCode: Int32) in
                guard let baseAddress = rawBuffer.baseAddress else { return (0, 0) }
                while true {
                    let result = Darwin.read(fileDescriptor, baseAddress, rawBuffer.count)
                    if result < 0 {
                        let err = errno
                        if err == EINTR {
                            continue
                        }
                        return (-1, err)
                    }
                    return (result, 0)
                }
            }
            if readOutcome.bytesRead < 0 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(readOutcome.errorCode))
            }
            if readOutcome.bytesRead == 0 {
                break
            }
            guard readOutcome.bytesRead <= remaining else { throw POSIXError(.EFBIG) }
            remaining -= readOutcome.bytesRead
            buffer.withUnsafeBytes { rawBuffer in
                hasher.update(
                    bufferPointer: UnsafeRawBufferPointer(rebasing: rawBuffer.prefix(readOutcome.bytesRead))
                )
            }
        }

        if Task.isCancelled {
            throw LibraryScanError.cancelled
        }
        return hexString(for: hasher.finalize())
    }
}
