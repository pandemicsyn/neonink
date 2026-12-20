import Darwin
import Foundation

/// Bounded input and storage limits enforced by `PrivateNoteStore` and `SharedCommentStore`.
public enum AnnotationLimits {
    public static let maxBodyCharacters = 16_384
    public static let maxQuoteCharacters = 16_384
    public static let maxContextCharacters = 512
    public static let maxRevisionCharacters = 512
    public static let maxRelativePathCharacters = 2_048
    public static let maxNotesPerDocument = 1_000
    public static let maxThreadsPerDocument = 500
    public static let maxMessagesPerThread = 200
    public static let maxTotalNotes = 20_000
    public static let maxTotalThreads = 10_000
    public static let maxStorageFileBytes = 32 * 1024 * 1024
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
            return "Annotation storage is unreadable or invalid."
        case .persistenceFailed:
            return "Could not save annotations to disk."
        }
    }
}

/// Summary of mutations applied by an atomic `applyReconciliation(deletes:renames:)` batch.
public struct AnnotationReconciliationResult: Equatable, Sendable {
    public let deletedCount: Int
    public let renamedCount: Int

    public var didMutate: Bool {
        deletedCount > 0 || renamedCount > 0
    }

    public static let empty = AnnotationReconciliationResult(deletedCount: 0, renamedCount: 0)

    public init(deletedCount: Int, renamedCount: Int) {
        self.deletedCount = deletedCount
        self.renamedCount = renamedCount
    }
}

// MARK: - Internal Input Validation

enum AnnotationValidation {
    static func validateDocumentID(_ documentID: DocumentID) throws {
        let rawPath = documentID.relativePath
        guard !rawPath.isEmpty,
              rawPath.count <= AnnotationLimits.maxRelativePathCharacters,
              !rawPath.contains("\0"),
              !rawPath.contains("\r"),
              !rawPath.contains("\n"),
              !rawPath.contains("\\"),
              !rawPath.hasPrefix("/"),
              !rawPath.hasSuffix("/") else {
            throw AnnotationStoreError.invalidDocumentPath
        }

        let components = rawPath.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty else {
            throw AnnotationStoreError.invalidDocumentPath
        }
        for component in components {
            if component.isEmpty || component == "." || component == ".." {
                throw AnnotationStoreError.invalidDocumentPath
            }
        }
    }

    static func validateAnchor(_ anchor: TextQuoteAnchor) throws {
        guard !anchor.quote.contains("\0"),
              anchor.quote.utf16.count <= AnnotationLimits.maxQuoteCharacters,
              !anchor.quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !anchor.prefix.contains("\0"),
              anchor.prefix.utf16.count <= AnnotationLimits.maxContextCharacters,
              !anchor.suffix.contains("\0"),
              anchor.suffix.utf16.count <= AnnotationLimits.maxContextCharacters,
              !anchor.anchoredRevision.contains("\0"),
              anchor.anchoredRevision.utf16.count <= AnnotationLimits.maxRevisionCharacters,
              !anchor.anchoredRevision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AnnotationStoreError.invalidAnchor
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
    let renames: [DocumentID: DocumentID]
    let renameDestinations: Set<DocumentID>

    var isEmpty: Bool {
        deletes.isEmpty && renames.isEmpty
    }

    static func validate(
        deletes: Set<DocumentID>,
        renames: [DocumentID: DocumentID]
    ) throws -> ValidatedAnnotationReconciliation {
        for documentID in deletes {
            try AnnotationValidation.validateDocumentID(documentID)
        }

        var effectiveRenames: [DocumentID: DocumentID] = [:]
        effectiveRenames.reserveCapacity(renames.count)
        var seenDestinations = Set<DocumentID>()
        seenDestinations.reserveCapacity(renames.count)

        for (source, destination) in renames {
            try AnnotationValidation.validateDocumentID(source)
            try AnnotationValidation.validateDocumentID(destination)
            guard source.libraryID == destination.libraryID else {
                throw AnnotationStoreError.invalidDocumentRename
            }
            guard seenDestinations.insert(destination).inserted else {
                throw AnnotationStoreError.invalidDocumentRename
            }
            if source != destination {
                effectiveRenames[source] = destination
            }
        }

        return ValidatedAnnotationReconciliation(
            deletes: deletes,
            renames: effectiveRenames,
            renameDestinations: Set(effectiveRenames.values)
        )
    }

    func apply<Record>(
        to records: [Record],
        documentID keyPath: WritableKeyPath<Record, DocumentID>
    ) -> (records: [Record], result: AnnotationReconciliationResult) {
        var updated: [Record] = []
        updated.reserveCapacity(records.count)
        var deletedCount = 0
        var renamedCount = 0

        for var record in records {
            let currentID = record[keyPath: keyPath]
            if let destination = renames[currentID] {
                record[keyPath: keyPath] = destination
                updated.append(record)
                renamedCount += 1
            } else if deletes.contains(currentID) || renameDestinations.contains(currentID) {
                deletedCount += 1
            } else {
                updated.append(record)
            }
        }

        return (
            records: updated,
            result: AnnotationReconciliationResult(
                deletedCount: deletedCount,
                renamedCount: renamedCount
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

    func fileExists() throws -> Bool {
        try validateExistingDirectoriesIfPresent()

        var st = stat()
        if Darwin.lstat(fileURL.path, &st) != 0 {
            if errno == ENOENT {
                return false
            }
            throw AnnotationStoreError.persistenceFailed
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw AnnotationStoreError.corruptedStorage
        }
        return true
    }

    func readDataIfExists() throws -> Data? {
        try validateExistingDirectoriesIfPresent()

        var st = stat()
        if Darwin.lstat(fileURL.path, &st) != 0 {
            if errno == ENOENT {
                return nil
            }
            throw AnnotationStoreError.persistenceFailed
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw AnnotationStoreError.corruptedStorage
        }
        guard st.st_size >= 0, st.st_size <= Int64(AnnotationLimits.maxStorageFileBytes) else {
            throw AnnotationStoreError.corruptedStorage
        }

        let fd = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT {
                return nil
            }
            if errno == ELOOP {
                throw AnnotationStoreError.corruptedStorage
            }
            throw AnnotationStoreError.persistenceFailed
        }
        defer {
            _ = Darwin.close(fd)
        }

        var fst = stat()
        guard Darwin.fstat(fd, &fst) == 0 else {
            throw AnnotationStoreError.persistenceFailed
        }
        guard (fst.st_mode & S_IFMT) == S_IFREG,
              fst.st_size >= 0,
              fst.st_size <= Int64(AnnotationLimits.maxStorageFileBytes) else {
            throw AnnotationStoreError.corruptedStorage
        }

        let maxBytes = AnnotationLimits.maxStorageFileBytes
        var result = Data()
        if fst.st_size > 0 {
            result.reserveCapacity(Int(fst.st_size))
        }

        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
                guard let baseAddress = rawBuffer.baseAddress else { return 0 }
                return Darwin.read(fd, baseAddress, rawBuffer.count)
            }
            if bytesRead < 0 {
                if errno == EINTR {
                    continue
                }
                throw AnnotationStoreError.persistenceFailed
            }
            if bytesRead == 0 {
                break
            }
            if result.count + bytesRead > maxBytes {
                throw AnnotationStoreError.corruptedStorage
            }
            result.append(contentsOf: buffer[0..<bytesRead])
        }

        return result
    }

    func withWriteLock<T>(_ body: () throws -> T) throws -> T {
        try ensureSecureDirectoriesExist()

        var lockFD: Int32 = -1
        while true {
            lockFD = Darwin.open(
                lockFileURL.path,
                O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK,
                mode_t(0o600)
            )
            if lockFD >= 0 {
                break
            }
            if errno == EINTR {
                continue
            }
            if errno == ELOOP {
                throw AnnotationStoreError.corruptedStorage
            }
            throw AnnotationStoreError.persistenceFailed
        }
        defer {
            _ = Darwin.close(lockFD)
        }

        return try body()
    }

    func writeDataAtomically(_ data: Data) throws {
        guard data.count <= AnnotationLimits.maxStorageFileBytes else {
            throw AnnotationStoreError.persistenceFailed
        }

        try ensureSecureDirectoriesExist()

        let tempURL = directoryURL.appendingPathComponent(
            ".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp",
            isDirectory: false
        )

        var fd = Darwin.open(
            tempURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard fd >= 0 else {
            throw AnnotationStoreError.persistenceFailed
        }

        var committed = false
        defer {
            if fd >= 0 {
                _ = Darwin.close(fd)
            }
            if !committed {
                _ = Darwin.unlink(tempURL.path)
            }
        }

        let wroteAll: Bool = data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return true }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(
                    fd,
                    baseAddress.advanced(by: offset),
                    rawBuffer.count - offset
                )
                if written < 0 {
                    if errno == EINTR {
                        continue
                    }
                    return false
                }
                if written == 0 {
                    return false
                }
                offset += written
            }
            return true
        }

        guard wroteAll, Darwin.fsync(fd) == 0 else {
            throw AnnotationStoreError.persistenceFailed
        }

        let closed = Darwin.close(fd)
        fd = -1
        guard closed == 0 else {
            throw AnnotationStoreError.persistenceFailed
        }

        guard Darwin.rename(tempURL.path, fileURL.path) == 0 else {
            throw AnnotationStoreError.persistenceFailed
        }

        committed = true
    }

    static func validateSchemaHeader(
        data: Data,
        expectedVersion: Int,
        collectionKey: String
    ) throws {
        guard let rawObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let versionNumber = rawObject["schemaVersion"] as? NSNumber,
              CFGetTypeID(versionNumber) != CFBooleanGetTypeID(),
              versionNumber.doubleValue == Double(expectedVersion),
              versionNumber.intValue == expectedVersion,
              rawObject[collectionKey] is [Any] else {
            throw AnnotationStoreError.corruptedStorage
        }
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        JSONDecoder()
    }

    // MARK: - Directory Validation

    private func validateExistingDirectoriesIfPresent() throws {
        for url in [annotationsRootURL, directoryURL] {
            var st = stat()
            if Darwin.lstat(url.path, &st) != 0 {
                if errno == ENOENT {
                    continue
                }
                throw AnnotationStoreError.persistenceFailed
            }
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw AnnotationStoreError.corruptedStorage
            }
        }
    }

    private func ensureSecureDirectoriesExist() throws {
        try validateExistingDirectoriesIfPresent()

        let fm = FileManager.default
        let stateDir = stateURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
            try fm.createDirectory(
                at: annotationsRootURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try fm.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw AnnotationStoreError.persistenceFailed
        }

        for url in [annotationsRootURL, directoryURL] {
            var st = stat()
            guard Darwin.lstat(url.path, &st) == 0 else {
                throw AnnotationStoreError.persistenceFailed
            }
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw AnnotationStoreError.corruptedStorage
            }
        }
    }
}

// MARK: - Internal Bounded Per-Actor Read Cache

struct AnnotationReadSnapshot<Record: Sendable>: Sendable {
    let records: [Record]
    private let recordsByDocument: [DocumentID: [Record]]?

    static var empty: Self {
        Self(records: [], recordsByDocument: [:])
    }

    init(
        records: [Record],
        documentID: (Record) -> DocumentID,
        sortForDisplay: ([Record]) -> [Record]
    ) {
        self.records = records
        var grouped: [DocumentID: [Record]] = [:]
        for record in records {
            grouped[documentID(record), default: []].append(record)
        }
        for key in grouped.keys {
            if let bucket = grouped[key], bucket.count > 1 {
                grouped[key] = sortForDisplay(bucket)
            }
        }
        self.recordsByDocument = grouped
    }

    init(uncachedRecords records: [Record]) {
        self.records = records
        self.recordsByDocument = nil
    }

    private init(records: [Record], recordsByDocument: [DocumentID: [Record]]?) {
        self.records = records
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

struct AnnotationReadCache<Record: Sendable>: Sendable {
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
}
