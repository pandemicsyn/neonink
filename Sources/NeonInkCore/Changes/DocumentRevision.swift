import CryptoKit
import Darwin
import Foundation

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
    }
}

/// Complete point-in-time discovery record for a single document inside a library.
public struct DocumentSnapshot: Hashable, Identifiable, Sendable {
    public let item: DocumentItem
    /// Stable lowercase 64-character SHA-256 hex digest of the raw file bytes.
    public let revision: String
    public let filesystemIdentity: FilesystemIdentity?

    public var id: DocumentID { item.id }

    public var metadata: DocumentRevisionMetadata {
        DocumentRevisionMetadata(
            documentID: item.id,
            revision: revision,
            filesystemIdentity: filesystemIdentity,
            fileSize: item.fileSize,
            modifiedAt: item.modifiedAt
        )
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
    /// Identity of the directory pinned during discovery. Synthetic snapshots may omit it.
    public let scannedRootIdentity: FilesystemIdentity?
    public let libraryID: UUID
    public let rootPath: String
    public let capturedAt: Date
    public let documents: [DocumentID: DocumentSnapshot]

    public init(
        libraryID: UUID,
        rootPath: String,
        capturedAt: Date = Date(),
        documents: [DocumentID: DocumentSnapshot],
        scannedRootIdentity: FilesystemIdentity? = nil
    ) {
        self.scannedRootIdentity = scannedRootIdentity
        self.libraryID = libraryID
        self.rootPath = rootPath
        self.capturedAt = capturedAt
        self.documents = documents
    }

    /// Deterministically sorted list of discovered `DocumentItem`s, matching `LibraryFileSystem.scanLibrary` order.
    public var sortedItems: [DocumentItem] {
        documents.values
            .map(\.item)
            .sorted { lhs, rhs in
                let cmp = lhs.relativePath.localizedStandardCompare(rhs.relativePath)
                if cmp != .orderedSame {
                    return cmp == .orderedAscending
                }
                return lhs.relativePath < rhs.relativePath
            }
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
    public let documents: [DocumentID: DocumentRevisionMetadata]

    public init(libraryID: UUID, documents: [DocumentID: DocumentRevisionMetadata] = [:]) {
        self.libraryID = libraryID
        self.documents = documents.filter { $0.key.libraryID == libraryID }
    }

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
    }

    private enum CodingKeys: String, CodingKey {
        case libraryID
        case documents
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let libraryID = try container.decode(UUID.self, forKey: .libraryID)
        let list = try container.decode([DocumentRevisionMetadata].self, forKey: .documents)
        self.init(libraryID: libraryID, metadata: list)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(libraryID, forKey: .libraryID)
        let sorted = documents.values.sorted { lhs, rhs in
            let cmp = lhs.documentID.relativePath.localizedStandardCompare(rhs.documentID.relativePath)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.documentID.relativePath < rhs.documentID.relativePath
        }
        try container.encode(sorted, forKey: .documents)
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

/// Bounded-memory streaming SHA-256 content revision hasher.
public enum DocumentRevisionHasher {
    public static let defaultChunkSize: Int = 64 * 1024 // 64 KiB
    public static let emptyContentRevision: String = sha256Hex(data: Data())

    /// Returns `true` when `revision` is a 64-character lowercase hexadecimal SHA-256 digest.
    public static func isValidRevision(_ revision: some StringProtocol) -> Bool {
        let utf8 = revision.utf8
        guard utf8.count == 64 else {
            return false
        }
        for byte in utf8 {
            let isDigit = byte >= 0x30 && byte <= 0x39 // '0'...'9'
            let isLowerHex = byte >= 0x61 && byte <= 0x66 // 'a'...'f'
            guard isDigit || isLowerHex else {
                return false
            }
        }
        return true
    }

    /// Computes a lowercase 64-character SHA-256 hex digest for in-memory bytes.
    public static func sha256Hex(data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return hexString(for: digest)
    }

    /// Opens `url` safely without following a leaf symlink (`O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`),
    /// verifies via `fstat` that the open descriptor refers to a regular file, and streams its bytes
    /// in bounded chunks to compute a lowercase SHA-256 hex digest.
    /// Checks `Task.isCancelled` between chunks and throws `LibraryScanError.cancelled` when cancelled.
    public static func sha256Hex(
        ofFileAt url: URL,
        chunkSize: Int = defaultChunkSize
    ) throws -> String {
        if Task.isCancelled {
            throw LibraryScanError.cancelled
        }

        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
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
    public static func sha256Hex(
        fileDescriptor: Int32,
        chunkSize: Int = defaultChunkSize
    ) throws -> String {
        try sha256Hex(fileDescriptor: fileDescriptor, chunkSize: chunkSize, maxBytes: Int.max)
    }

    /// Bound work even when a file grows during a read. The caller retains the descriptor.
    static func sha256Hex(fileDescriptor: Int32, chunkSize: Int = defaultChunkSize, maxBytes: Int) throws -> String {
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

    private static func hexString(for digest: SHA256.Digest) -> String {
        var output = String()
        output.reserveCapacity(64)
        for byte in digest {
            let high = hexDigits[Int(byte >> 4)]
            let low = hexDigits[Int(byte & 0x0F)]
            output.append(high)
            output.append(low)
        }
        return output
    }

    private static let hexDigits: [Character] = Array("0123456789abcdef")
}
