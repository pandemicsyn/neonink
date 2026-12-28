import Darwin
import Foundation

/// Bounded input and storage limits enforced by `PrivateNoteStore` and `SharedCommentStore`.
public enum AnnotationLimits {
    public static let maxBodyCharacters = 16_384
    public static let maxRelativePathCharacters = 2_048
    public static let maxNotesPerDocument = 1_000
    public static let maxThreadsPerDocument = 500
    public static let maxMessagesPerThread = 200
    public static let maxTotalNotes = 20_000
    public static let maxTotalThreads = 10_000
    public static let maxStorageFileBytes = 32 * 1024 * 1024

    /// Returns `true` when `relativePath` satisfies annotation storage document-path rules
    /// (non-empty relative forward-slash path with no traversal segments, NUL, CR/LF,
    /// backslash, or length exceeding `maxRelativePathCharacters`).
    public static func isSupportedRelativePath(_ relativePath: String) -> Bool {
        AnnotationValidation.classifyRelativePath(relativePath) == .valid
    }
}

/// Fail-closed errors returned by `PrivateNoteStore` and `SharedCommentStore`.
///
/// Error descriptions intentionally omit filesystem paths, library names, and user annotation text.
public enum AnnotationStoreError: Error, LocalizedError, Equatable, Sendable {
    case invalidDocumentPath
    case invalidDocumentRename
    case invalidAnchor
    case emptyBody
    case invalidBody
    case bodyTooLong(maxCharacters: Int)
    case capacityExceeded(limit: Int)
    case noteNotFound(UUID)
    case threadNotFound(UUID)
    case corruptedStorage
    case persistenceFailed

    public var errorDescription: String? {
        switch self {
        case .invalidDocumentPath:
            return "The document path is invalid."
        case .invalidDocumentRename:
            return "Document renames must stay within the same library and use unique destinations."
        case .invalidAnchor:
            return "The passage anchor is invalid or exceeds size limits."
        case .emptyBody:
            return "Comment text cannot be empty."
        case .invalidBody:
            return "Annotation text contains unsupported control characters."
        case .bodyTooLong(let maxCharacters):
            return "Annotation text exceeds the maximum length of \(maxCharacters) characters."
        case .capacityExceeded(let limit):
            return "Annotation storage limit (\(limit)) has been reached."
        case .noteNotFound:
            return "The requested private note was not found for this document."
        case .threadNotFound:
            return "The requested shared comment thread was not found for this document."
        case .corruptedStorage:
            return "Annotation storage is unreadable or invalid. Quit Neon Ink and preserve the affected file in Application Support before attempting recovery. Keep shared feedback offline until reviewed."
        case .persistenceFailed:
            return "Could not save annotations to disk."
        }
    }
}

/// Summary of mutations applied by an atomic `applyReconciliation(...)` batch.
public struct AnnotationReconciliationResult: Equatable, Sendable {
    public let deletedCount: Int
    public let renamedCount: Int
    public let tombstonedCount: Int
    public let restoredCount: Int

    public var didMutate: Bool {
        deletedCount > 0 || renamedCount > 0 || tombstonedCount > 0 || restoredCount > 0
    }

    public static let empty = AnnotationReconciliationResult(
        deletedCount: 0,
        renamedCount: 0,
        tombstonedCount: 0,
        restoredCount: 0
    )

    public init(
        deletedCount: Int,
        renamedCount: Int,
        tombstonedCount: Int = 0,
        restoredCount: Int = 0
    ) {
        self.deletedCount = deletedCount
        self.renamedCount = renamedCount
        self.tombstonedCount = tombstonedCount
        self.restoredCount = restoredCount
    }
}

/// Durable tombstone wrapping a temporarily deleted annotation record scoped to the exact
/// former document identity (`record.documentID`) and content revision (`deletedRevision`).
struct PersistedAnnotationTombstone<Record: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    var record: Record
    var deletedRevision: String
}

struct AnnotationTombstoneBucketKey: Hashable, Sendable {
    let documentID: DocumentID
    let deletedRevision: String
}

// MARK: - Internal Input Validation

enum AnnotationValidation {
    enum DocumentIDClassification: Equatable, Sendable {
        case valid
        /// Structurally safe relative POSIX path that exceeds store path rules
        /// (e.g. contains `\`, `\r`, `\n`, or exceeds `AnnotationLimits.maxRelativePathCharacters`).
        case unsupportedFilesystemPath
        /// Structurally malformed or unsafe path (empty, NUL, leading/trailing `/`, empty segment,
        /// or `.` / `..` traversal segment).
        case malformed
    }

    static func classifyRelativePath(_ rawPath: String) -> DocumentIDClassification {
        guard !rawPath.isEmpty,
              !rawPath.contains("\0"),
              !rawPath.hasPrefix("/"),
              !rawPath.hasSuffix("/") else {
            return .malformed
        }

        let components = rawPath.split(separator: "/", omittingEmptySubsequences: false)
        for component in components {
            if component.isEmpty || component == "." || component == ".." {
                return .malformed
            }
        }

        guard rawPath.count <= AnnotationLimits.maxRelativePathCharacters,
              !rawPath.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\\" }) else {
            return .unsupportedFilesystemPath
        }

        return .valid
    }

    static func classifyDocumentID(_ documentID: DocumentID) -> DocumentIDClassification {
        classifyRelativePath(documentID.relativePath)
    }

    static func validateDocumentID(_ documentID: DocumentID) throws {
        guard classifyDocumentID(documentID) == .valid else {
            throw AnnotationStoreError.invalidDocumentPath
        }
    }

    static func validateRevision(_ revision: String, allowLegacyPadding: Bool = false) throws {
        let trimmed = revision.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !revision.contains("\0"),
              revision.utf16.count <= TextQuoteAnchor.maxRevisionUTF16Length,
              !trimmed.isEmpty,
              allowLegacyPadding || trimmed == revision else {
            throw AnnotationStoreError.invalidAnchor
        }
    }

    static func validateAnchor(_ anchor: TextQuoteAnchor, persisted: Bool = false) throws {
        // Earlier versions accepted padded anchor IDs. Preserve their exact identity on disk.
        try validateRevision(anchor.anchoredRevision, allowLegacyPadding: persisted)
        guard !anchor.quote.contains("\0"),
              anchor.quote.utf16.count <= TextQuoteAnchor.maxQuoteUTF16Length,
              !anchor.quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !anchor.prefix.contains("\0"),
              anchor.prefix.utf16.count <= TextQuoteAnchor.maxContextUTF16Length,
              !anchor.suffix.contains("\0"),
              anchor.suffix.utf16.count <= TextQuoteAnchor.maxContextUTF16Length else {
            throw AnnotationStoreError.invalidAnchor
        }
    }

    private struct CreationKey: Hashable {
        let documentID: DocumentID
        let createdAt: Date
    }

    /// Legacy staged renames could combine multiple batches on a document, but never
    /// split records created at the same instant across the staging cutoff. Keep those
    /// batches readable within the file and total record limits so users can reduce them.
    static func validatePersistedCounts(_ records: [some AnnotationSortableRecord], maxPerDocument: Int) throws {
        guard records.count > maxPerDocument else { return }
        var counts: [CreationKey: Int] = [:]
        for record in records {
            let key = CreationKey(documentID: record.documentID, createdAt: record.createdAt)
            counts[key, default: 0] += 1
            guard counts[key, default: 0] <= maxPerDocument else {
                throw AnnotationStoreError.corruptedStorage
            }
        }
    }

    static func validateBody(_ body: String, allowEmpty: Bool) throws -> String {
        guard !body.contains("\0") else {
            throw AnnotationStoreError.invalidBody
        }
        guard body.count <= AnnotationLimits.maxBodyCharacters else {
            throw AnnotationStoreError.bodyTooLong(maxCharacters: AnnotationLimits.maxBodyCharacters)
        }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !allowEmpty && trimmed.isEmpty {
            throw AnnotationStoreError.emptyBody
        }
        return trimmed
    }

    static func validatePersistedBody(_ body: String, allowEmpty: Bool) -> Bool {
        guard !body.contains("\0"),
              body.count <= AnnotationLimits.maxBodyCharacters else {
            return false
        }
        if !allowEmpty && body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        return true
    }
}

// MARK: - Internal Batch Reconciliation

struct ValidatedAnnotationReconciliation: Sendable {
    let deletes: Set<DocumentID>
    let tombstones: [DocumentID: String]
    let restores: [DocumentID: String]
    let recreated: Set<DocumentID>
    let renames: [DocumentID: DocumentID]
    let validRenameDestinations: Set<DocumentID>
    let overwrittenDestinations: Set<DocumentID>
    let tombstonedUnsupportedRenames: [DocumentID: String?]

    var isEmpty: Bool {
        deletes.isEmpty
            && tombstones.isEmpty
            && restores.isEmpty
            && recreated.isEmpty
            && renames.isEmpty
            && overwrittenDestinations.isEmpty
            && tombstonedUnsupportedRenames.isEmpty
    }

    var isRestoreOnly: Bool {
        !restores.isEmpty
            && deletes.isEmpty
            && tombstones.isEmpty
            && recreated.isEmpty
            && renames.isEmpty
            && overwrittenDestinations.isEmpty
            && tombstonedUnsupportedRenames.isEmpty
    }

    static func validate(
        deletes: Set<DocumentID>,
        tombstones: [DocumentID: String] = [:],
        restores: [DocumentID: String] = [:],
        recreated: Set<DocumentID> = [],
        renames: [DocumentID: DocumentID]
    ) throws -> ValidatedAnnotationReconciliation {
        var validDeletes = Set<DocumentID>()
        validDeletes.reserveCapacity(deletes.count)
        for documentID in deletes {
            switch AnnotationValidation.classifyDocumentID(documentID) {
            case .valid:
                validDeletes.insert(documentID)
            case .unsupportedFilesystemPath:
                continue
            case .malformed:
                throw AnnotationStoreError.invalidDocumentPath
            }
        }

        var validTombstones: [DocumentID: String] = [:]
        validTombstones.reserveCapacity(tombstones.count)
        for (documentID, revision) in tombstones {
            switch AnnotationValidation.classifyDocumentID(documentID) {
            case .valid:
                try AnnotationValidation.validateRevision(revision)
                validTombstones[documentID] = revision
            case .unsupportedFilesystemPath:
                continue
            case .malformed:
                throw AnnotationStoreError.invalidDocumentPath
            }
        }

        var validRestores: [DocumentID: String] = [:]
        validRestores.reserveCapacity(restores.count)
        for (documentID, revision) in restores {
            switch AnnotationValidation.classifyDocumentID(documentID) {
            case .valid:
                try AnnotationValidation.validateRevision(revision)
                if revision != DocumentRevisionHasher.emptyContentRevision {
                    validRestores[documentID] = revision
                }
            case .unsupportedFilesystemPath:
                continue
            case .malformed:
                throw AnnotationStoreError.invalidDocumentPath
            }
        }

        var validRecreated = Set<DocumentID>()
        validRecreated.reserveCapacity(recreated.count)
        for documentID in recreated {
            switch AnnotationValidation.classifyDocumentID(documentID) {
            case .valid:
                validRecreated.insert(documentID)
            case .unsupportedFilesystemPath:
                continue
            case .malformed:
                throw AnnotationStoreError.invalidDocumentPath
            }
        }

        var effectiveRenames: [DocumentID: DocumentID] = [:]
        effectiveRenames.reserveCapacity(renames.count)
        var validRenameDestinations = Set<DocumentID>()
        validRenameDestinations.reserveCapacity(renames.count)
        var overwrittenDestinations = Set<DocumentID>()
        overwrittenDestinations.reserveCapacity(renames.count)
        var tombstonedUnsupportedRenames: [DocumentID: String?] = [:]
        var seenDestinations = Set<DocumentID>()
        seenDestinations.reserveCapacity(renames.count)

        for (source, destination) in renames {
            let sourceClass = AnnotationValidation.classifyDocumentID(source)
            let destClass = AnnotationValidation.classifyDocumentID(destination)
            if sourceClass == .malformed || destClass == .malformed {
                throw AnnotationStoreError.invalidDocumentPath
            }
            guard source.libraryID == destination.libraryID else {
                throw AnnotationStoreError.invalidDocumentRename
            }
            guard seenDestinations.insert(destination).inserted else {
                throw AnnotationStoreError.invalidDocumentRename
            }
            guard source != destination else {
                continue
            }

            switch (sourceClass, destClass) {
            case (.valid, .valid):
                effectiveRenames[source] = destination
                validRenameDestinations.insert(destination)
                overwrittenDestinations.insert(destination)
            case (.unsupportedFilesystemPath, .valid):
                // An unsupported source cannot hold annotations, but it still overwrote
                // `destination` on disk, so stale active annotations on `destination` must not linger.
                overwrittenDestinations.insert(destination)
            case (.valid, .unsupportedFilesystemPath):
                // `source` moved to a path the store cannot persist; tombstone its annotations
                // under `source` so they are neither silently lost nor left active at the vacated path.
                tombstonedUnsupportedRenames.updateValue(validTombstones[source], forKey: source)
            case (.unsupportedFilesystemPath, .unsupportedFilesystemPath):
                continue
            case (.malformed, _), (_, .malformed):
                throw AnnotationStoreError.invalidDocumentPath
            }
        }

        return ValidatedAnnotationReconciliation(
            deletes: validDeletes,
            tombstones: validTombstones,
            restores: validRestores,
            recreated: validRecreated,
            renames: effectiveRenames,
            validRenameDestinations: validRenameDestinations,
            overwrittenDestinations: overwrittenDestinations,
            tombstonedUnsupportedRenames: tombstonedUnsupportedRenames
        )
    }

    /// Called under the store lock. Receipts are saved only with the resulting records.
    func pendingReconciliation(operationID: UUID?, receipts: inout [String: UUID]?) -> Self {
        guard let operationID else { return self }
        let libraries = Set(overwrittenDestinations.map(\.libraryID))
            .union(tombstonedUnsupportedRenames.keys.map(\.libraryID))
        let completed = libraries.filter { receipts?[$0.uuidString] == operationID }
        for library in libraries.subtracting(completed) {
            if receipts == nil { receipts = [:] }
            receipts?[library.uuidString] = operationID
        }
        guard !completed.isEmpty else { return self }
        func pending(_ document: DocumentID) -> Bool { !completed.contains(document.libraryID) }
        return Self(
            deletes: deletes.filter(pending),
            tombstones: tombstones.filter { pending($0.key) },
            restores: restores.filter { pending($0.key) },
            recreated: recreated.filter(pending),
            renames: renames.filter { pending($0.key) },
            validRenameDestinations: validRenameDestinations.filter(pending),
            overwrittenDestinations: overwrittenDestinations.filter(pending),
            tombstonedUnsupportedRenames: tombstonedUnsupportedRenames.filter { pending($0.key) }
        )
    }

    func apply<Record: AnnotationSortableRecord & Codable & Equatable & Sendable>(
        activeRecords: [Record],
        existingTombstones: [PersistedAnnotationTombstone<Record>],
        documentID keyPath: WritableKeyPath<Record, DocumentID>,
        anchoredRevision: (Record) -> String, stagedAt: Date? = nil,
        maxPerDocument: Int
    ) throws -> (
        activeRecords: [Record],
        tombstones: [PersistedAnnotationTombstone<Record>],
        result: AnnotationReconciliationResult
    ) {
        var updatedActive: [Record] = []
        updatedActive.reserveCapacity(activeRecords.count)
        var newlyCreatedTombstones: [PersistedAnnotationTombstone<Record>] = []
        var overwrittenActiveDocumentIDs = Set<DocumentID>()
        var deletedCount = 0
        var renamedCount = 0
        var movedDestinations = Set<DocumentID>()
        var tombstonedCount = 0

        for var record in activeRecords {
            if let stagedAt, record.createdAt > stagedAt {
                updatedActive.append(record)
                continue
            }
            let currentID = record[keyPath: keyPath]
            if let destination = renames[currentID] {
                record[keyPath: keyPath] = destination
                updatedActive.append(record)
                renamedCount += 1
                movedDestinations.insert(destination)
            } else if let maybeRevision = tombstonedUnsupportedRenames[currentID] {
                let revision = maybeRevision ?? anchoredRevision(record)
                newlyCreatedTombstones.append(
                    PersistedAnnotationTombstone(record: record, deletedRevision: revision)
                )
                tombstonedCount += 1
            } else if let deletedRevision = tombstones[currentID] {
                newlyCreatedTombstones.append(
                    PersistedAnnotationTombstone(record: record, deletedRevision: deletedRevision)
                )
                tombstonedCount += 1
            } else if deletes.contains(currentID) || overwrittenDestinations.contains(currentID) {
                if overwrittenDestinations.contains(currentID) {
                    overwrittenActiveDocumentIDs.insert(currentID)
                }
                deletedCount += 1
            } else if recreated.contains(currentID) {
                let recordAnchorRevision = anchoredRevision(record)
                if let incomingRevision = restores[currentID],
                   recordAnchorRevision == incomingRevision {
                    updatedActive.append(record)
                } else {
                    newlyCreatedTombstones.append(
                        PersistedAnnotationTombstone(record: record, deletedRevision: recordAnchorRevision)
                    )
                    tombstonedCount += 1
                }
            } else {
                updatedActive.append(record)
            }
        }

        // Count after routing: late destination records survive even if encountered
        // after the incoming records. Leave unrelated legacy overages recoverable.
        if !movedDestinations.isEmpty {
            var counts: [DocumentID: Int] = [:]
            for record in updatedActive where movedDestinations.contains(record.documentID) {
                let next = counts[record.documentID, default: 0] + 1
                guard next <= maxPerDocument else {
                    throw AnnotationStoreError.capacityExceeded(limit: maxPerDocument)
                }
                counts[record.documentID] = next
            }
        }

        // Only restore from tombstones that already existed before this batch, never from
        // tombstones created in this same batch, and never onto valid rename destinations,
        // destinations whose active annotations were just overwritten, or paths with active records.
        var restoredCount = 0
        var survivingTombstones: [PersistedAnnotationTombstone<Record>] = []
        survivingTombstones.reserveCapacity(existingTombstones.count + newlyCreatedTombstones.count)

        if !restores.isEmpty && !existingTombstones.isEmpty {
            var activeDocumentIDs = Set<DocumentID>()
            activeDocumentIDs.reserveCapacity(updatedActive.count)
            for record in updatedActive {
                activeDocumentIDs.insert(record[keyPath: keyPath])
            }

            var restoredCountsByDocument: [DocumentID: Int] = [:]
            for tombstone in existingTombstones {
                let docID = tombstone.record[keyPath: keyPath]
                if let incomingRevision = restores[docID],
                   tombstone.deletedRevision == incomingRevision,
                   !validRenameDestinations.contains(docID),
                   !overwrittenActiveDocumentIDs.contains(docID),
                   !activeDocumentIDs.contains(docID) {
                    let nextCount = (restoredCountsByDocument[docID] ?? 0) + 1
                    guard nextCount <= maxPerDocument else {
                        throw AnnotationStoreError.capacityExceeded(limit: maxPerDocument)
                    }
                    restoredCountsByDocument[docID] = nextCount
                    updatedActive.append(tombstone.record)
                    restoredCount += 1
                } else {
                    survivingTombstones.append(tombstone)
                }
            }
        } else {
            survivingTombstones.append(contentsOf: existingTombstones)
        }

        survivingTombstones.append(contentsOf: newlyCreatedTombstones)

        if tombstonedCount > 0 {
            var tombstoneCounts: [AnnotationTombstoneBucketKey: Int] = [:]
            tombstoneCounts.reserveCapacity(survivingTombstones.count)
            for tombstone in survivingTombstones {
                let key = AnnotationTombstoneBucketKey(
                    documentID: tombstone.record[keyPath: keyPath],
                    deletedRevision: tombstone.deletedRevision
                )
                let nextCount = (tombstoneCounts[key] ?? 0) + 1
                guard nextCount <= maxPerDocument else {
                    throw AnnotationStoreError.capacityExceeded(limit: maxPerDocument)
                }
                tombstoneCounts[key] = nextCount
            }
        }

        return (
            activeRecords: updatedActive,
            tombstones: survivingTombstones,
            result: AnnotationReconciliationResult(
                deletedCount: deletedCount,
                renamedCount: renamedCount,
                tombstonedCount: tombstonedCount,
                restoredCount: restoredCount
            )
        )
    }
}

// MARK: - Internal Atomic File Storage

struct AnnotationFileStorage: Sendable {
    let stateURL: URL
    let annotationsRootURL: URL
    let directoryURL: URL
    let fileURL: URL
    let lockFileURL: URL

    init(stateURL: URL, subdirectoryName: String, fileName: String) {
        let standardizedStateURL = stateURL.standardizedFileURL
        let annotationsRoot = standardizedStateURL
            .deletingLastPathComponent()
            .appendingPathComponent("Annotations", isDirectory: true)
            .standardizedFileURL
        let storeDirectory = annotationsRoot
            .appendingPathComponent(subdirectoryName, isDirectory: true)
            .standardizedFileURL

        self.stateURL = standardizedStateURL
        self.annotationsRootURL = annotationsRoot
        self.directoryURL = storeDirectory
        self.fileURL = storeDirectory
            .appendingPathComponent(fileName, isDirectory: false)
            .standardizedFileURL
        self.lockFileURL = storeDirectory
            .appendingPathComponent(".lock", isDirectory: false)
            .standardizedFileURL
    }

    private func withDirectory<T>(create: Bool, missing: T, _ body: (Int32) throws -> T) throws -> T {
        do {
            guard let base = try AppStateFileStorage.openBaseDirectory(
                at: stateURL.deletingLastPathComponent(), createIfMissing: create
            ) else { return missing }
            defer { _ = Darwin.close(base) }
            guard let root = try AppStateFileStorage.openChildDirectory(
                parentFD: base, name: annotationsRootURL.lastPathComponent,
                fullPath: annotationsRootURL.path, createIfMissing: create
            ) else { return missing }
            defer { _ = Darwin.close(root) }
            guard let directory = try AppStateFileStorage.openChildDirectory(
                parentFD: root, name: directoryURL.lastPathComponent,
                fullPath: directoryURL.path, createIfMissing: create
            ) else { return missing }
            defer { _ = Darwin.close(directory) }
            return try body(directory)
        } catch let error as AppStateFileStorageError {
            // Never propagate app-state paths to callers or crash reports.
            switch error {
            case .ioFailure: throw AnnotationStoreError.persistenceFailed
            case .symlinkRefused, .notRegularFile, .exceedsLimit: throw AnnotationStoreError.corruptedStorage
            }
        }
    }

    func corruptedFileForFinder(validate: () throws -> Void) -> URL? {
        do {
            try validate()
        } catch AnnotationStoreError.corruptedStorage {
            // Corruption also covers unsafe paths. Only reveal a regular file.
            return (try? fileExists()) == true ? fileURL : nil
        } catch {}
        return nil
    }

    func fileExists() throws -> Bool {
        try withDirectory(create: false, missing: false) { directory in
            switch AppStateFileStorage.inspectRegularFile(inDirectoryFD: directory, name: fileURL.lastPathComponent) {
            case .regularFile: return true
            case .missing: return false
            case .invalidOrSymlink: throw AnnotationStoreError.corruptedStorage
            }
        }
    }

    func readDataIfExists() throws -> Data? {
        try withDirectory(create: false, missing: nil) { directory in
            let name = fileURL.lastPathComponent
            switch AppStateFileStorage.inspectRegularFile(inDirectoryFD: directory, name: name) {
            case .missing: return nil
            case .invalidOrSymlink: throw AnnotationStoreError.corruptedStorage
            case .regularFile: break
            }
            return try AppStateFileStorage.readBoundedRegularFile(
                inDirectoryFD: directory, name: name, fullPath: fileURL.path,
                maxBytes: AnnotationLimits.maxStorageFileBytes
            )?.data
        }
    }

    func withWriteLock<T>(_ body: () throws -> T) throws -> T {
        guard let result: T = try withDirectory(create: true, missing: nil, { directory -> T? in
            var lockFD: Int32
            repeat {
                lockFD = Darwin.openat(directory, lockFileURL.lastPathComponent,
                                       O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK, mode_t(0o600))
            } while lockFD < 0 && errno == EINTR
            guard lockFD >= 0 else {
                throw errno == ELOOP ? AnnotationStoreError.corruptedStorage : AnnotationStoreError.persistenceFailed
            }
            defer { _ = Darwin.close(lockFD) }
            var info = stat()
            guard Darwin.fstat(lockFD, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
                throw AnnotationStoreError.corruptedStorage
            }
            return try body()
        }) else { throw AnnotationStoreError.persistenceFailed }
        return result
    }

    func writeDataAtomically(_ data: Data, resetting: Bool) throws {
        guard data.count <= AnnotationLimits.maxStorageFileBytes else {
            throw AnnotationStoreError.persistenceFailed
        }
        let written = try withDirectory(create: false, missing: false) { directory in
            let name = fileURL.lastPathComponent
            // Only a deliberate reset may remove a broken link. Never open its target.
            if resetting {
                var info = stat()
                if Darwin.fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                   (info.st_mode & S_IFMT) == S_IFLNK,
                   Darwin.unlinkat(directory, name, 0) != 0 {
                    throw AnnotationStoreError.persistenceFailed
                }
            }
            try AppStateFileStorage.writeAtomically(data: data, inDirectoryFD: directory,
                                                    targetName: name, targetPath: fileURL.path, noClobber: false, operation: "save annotations")
            return true
        }
        guard written else { throw AnnotationStoreError.persistenceFailed }
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        JSONDecoder()
    }
}

// MARK: - Internal Bounded Per-Actor Read Cache

struct AnnotationReadSnapshot<Record: Codable & Equatable & Sendable>: Sendable {
    var completedRenames: [String: UUID]?
    let records: [Record]
    let tombstones: [PersistedAnnotationTombstone<Record>]
    private let recordsByDocument: [DocumentID: [Record]]?

    static var empty: Self {
        Self(records: [], tombstones: [], recordsByDocument: [:])
    }

    init(
        records: [Record],
        tombstones: [PersistedAnnotationTombstone<Record>] = [],
        documentID: (Record) -> DocumentID,
        sortForDisplay: ([Record]) -> [Record]
    ) {
        self.records = records
        self.tombstones = tombstones
        var grouped: [DocumentID: [Record]] = [:]
        for record in records {
            let docID = documentID(record)
            grouped[docID, default: []].append(record)
        }
        for key in grouped.keys {
            if let bucket = grouped[key], bucket.count > 1 {
                grouped[key] = sortForDisplay(bucket)
            }
        }
        self.recordsByDocument = grouped
    }

    init(
        uncachedRecords records: [Record],
        tombstones: [PersistedAnnotationTombstone<Record>] = []
    ) {
        self.records = records
        self.tombstones = tombstones
        self.recordsByDocument = nil
    }

    private init(
        records: [Record],
        tombstones: [PersistedAnnotationTombstone<Record>],
        recordsByDocument: [DocumentID: [Record]]?
    ) {
        self.records = records
        self.tombstones = tombstones
        self.recordsByDocument = recordsByDocument
    }

    func records(
        for documentID: DocumentID,
        documentID keyPath: KeyPath<Record, DocumentID>,
        sortForDisplay: ([Record]) -> [Record]
    ) -> [Record] {
        if let recordsByDocument {
            return recordsByDocument[documentID] ?? []
        }
        return sortForDisplay(records.filter { $0[keyPath: keyPath] == documentID })
    }

    func record(
        for documentID: DocumentID,
        documentID keyPath: KeyPath<Record, DocumentID>,
        where predicate: (Record) -> Bool
    ) -> Record? {
        if let recordsByDocument {
            return recordsByDocument[documentID]?.first(where: predicate)
        }
        return records.first { $0[keyPath: keyPath] == documentID && predicate($0) }
    }
}

struct AnnotationReadCache<Record: Codable & Equatable & Sendable>: Sendable {
    static var defaultMaxCachedBytes: Int { 4 * 1024 * 1024 }

    private struct Entry: Sendable {
        let rawData: Data
        let snapshot: AnnotationReadSnapshot<Record>
    }

    let maxCachedBytes: Int
    private var entry: Entry?
    private(set) var decodeCount: Int = 0

    init(maxCachedBytes: Int = Self.defaultMaxCachedBytes) {
        self.maxCachedBytes = max(0, maxCachedBytes)
    }

    var cachedByteCount: Int {
        entry?.rawData.count ?? 0
    }

    /// Recheck bytes through a fresh, validated descriptor on every read. Metadata
    /// alone cannot distinguish equal-length edits with restored timestamps.
    mutating func load(
        from storage: AnnotationFileStorage,
        documentID: (Record) -> DocumentID,
        sortForDisplay: ([Record]) -> [Record],
        decode: (Data) throws -> ([Record], [PersistedAnnotationTombstone<Record>], [String: UUID]?)
    ) throws -> AnnotationReadSnapshot<Record> {
        do {
            guard let data = try storage.readDataIfExists() else {
                clear()
                return .empty
            }
            if let cached = snapshot(matching: data) { return cached }
            clear()
            recordDecode()
            let (records, tombstones, completed) = try decode(data)
            var result = data.count <= maxCachedBytes
                ? AnnotationReadSnapshot(records: records, tombstones: tombstones, documentID: documentID, sortForDisplay: sortForDisplay)
                : AnnotationReadSnapshot(uncachedRecords: records, tombstones: tombstones)
            result.completedRenames = completed
            store(rawData: data, snapshot: result)
            return result
        } catch {
            clear()
            throw error
        }
    }

    mutating func save(
        _ payload: some Encodable,
        to storage: AnnotationFileStorage,
        resetting: Bool,
        completedRenames: [String: UUID]?,
        records: [Record],
        tombstones: [PersistedAnnotationTombstone<Record>],
        documentID: (Record) -> DocumentID,
        sortForDisplay: ([Record]) -> [Record]
    ) throws {
        clear()
        guard let data = try? AnnotationFileStorage.makeEncoder().encode(payload) else {
            throw AnnotationStoreError.persistenceFailed
        }
        try storage.writeDataAtomically(data, resetting: resetting)
        guard data.count <= maxCachedBytes else { return }
        var snapshot = AnnotationReadSnapshot(
            records: records, tombstones: tombstones, documentID: documentID, sortForDisplay: sortForDisplay
        )
        snapshot.completedRenames = completedRenames
        store(rawData: data, snapshot: snapshot)
    }

    func snapshot(matching rawData: Data) -> AnnotationReadSnapshot<Record>? {
        guard let entry, entry.rawData == rawData else {
            return nil
        }
        return entry.snapshot
    }

    mutating func store(rawData: Data, snapshot: AnnotationReadSnapshot<Record>) {
        guard rawData.count <= maxCachedBytes else {
            entry = nil
            return
        }
        entry = Entry(rawData: rawData, snapshot: snapshot)
    }

    mutating func recordDecode() {
        decodeCount += 1
    }

    mutating func clear() {
        entry = nil
    }

    mutating func storageFileExists(in storage: AnnotationFileStorage) throws -> Bool {
        do {
            let exists = try storage.fileExists()
            if !exists {
                clear()
            }
            return exists
        } catch {
            clear()
            throw error
        }
    }
}

// MARK: - Internal Record Sorting

protocol AnnotationSortableRecord {
    var id: UUID { get }
    var documentID: DocumentID { get }
    var createdAt: Date { get }
}

extension PrivateNote: AnnotationSortableRecord {}
extension SharedCommentThread: AnnotationSortableRecord {}

enum AnnotationRecordSorting {
    static func sortForDisplay<Record: AnnotationSortableRecord>(_ records: [Record]) -> [Record] {
        records.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    static func sortForStorage<Record: AnnotationSortableRecord>(_ records: [Record]) -> [Record] {
        records.sorted { lhs, rhs in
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

    static func sortTombstonesForStorage<Record: AnnotationSortableRecord & Codable & Equatable & Sendable>(
        _ tombstones: [PersistedAnnotationTombstone<Record>]
    ) -> [PersistedAnnotationTombstone<Record>] {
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
