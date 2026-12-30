import Foundation

/// Describes which write contract operation was requested or performed.
public enum DocumentWriteOperation: String, Codable, Equatable, Hashable, Sendable {
    case create
    case replaceSection = "replace_section"
    case replaceDocument = "replace_document"
}

/// Configurable safety bounds for document writes.
public struct DocumentWriteLimits: Equatable, Hashable, Sendable {
    /// Maximum UTF-8 byte length of incoming `content`.
    public var maxInputBytes: Int
    /// Maximum UTF-8 byte length of an existing or resulting document.
    public var maxFileBytes: Int
    /// Maximum UTF-8 byte length of the returned unified diff preview.
    public var maxDiffBytes: Int
    /// Maximum time in seconds to wait for a cooperating writer lock.
    public var lockTimeoutSeconds: TimeInterval

    public init(
        maxInputBytes: Int = 2 * 1024 * 1024,
        maxFileBytes: Int = 4 * 1024 * 1024,
        maxDiffBytes: Int = 256 * 1024,
        lockTimeoutSeconds: TimeInterval = 10.0
    ) {
        self.maxInputBytes = max(1, maxInputBytes)
        self.maxFileBytes = max(self.maxInputBytes, maxFileBytes)
        self.maxDiffBytes = max(256, maxDiffBytes)
        self.lockTimeoutSeconds = max(0.05, lockTimeoutSeconds)
    }

    public static let `default` = DocumentWriteLimits()
}

/// Bounded unified diff and summary statistics returned for both previews and committed writes.
public struct DocumentWriteDiff: Codable, Equatable, Hashable, Sendable {
    public let unifiedDiff: String
    public let truncated: Bool
    public let addedLines: Int
    public let removedLines: Int
    public let totalHunks: Int
    public let hasChanges: Bool
    public let priorBytes: Int
    public let newBytes: Int

    public init(
        unifiedDiff: String,
        truncated: Bool,
        addedLines: Int,
        removedLines: Int,
        totalHunks: Int,
        hasChanges: Bool,
        priorBytes: Int,
        newBytes: Int
    ) {
        self.unifiedDiff = unifiedDiff
        self.truncated = truncated
        self.addedLines = addedLines
        self.removedLines = removedLines
        self.totalHunks = totalHunks
        self.hasChanges = hasChanges
        self.priorBytes = priorBytes
        self.newBytes = newBytes
    }

    private enum CodingKeys: String, CodingKey {
        case unifiedDiff = "unified_diff"
        case truncated
        case addedLines = "added_lines"
        case removedLines = "removed_lines"
        case totalHunks = "total_hunks"
        case hasChanges = "has_changes"
        case priorBytes = "prior_bytes"
        case newBytes = "new_bytes"
    }
}

/// Result returned by `MCPWriteService.apply(...)` and `HumanMarkdownSaveService.save(...)`.
/// Encoded wire JSON contains only library UUID and relative path — never host filesystem paths,
/// inode/device identifiers, or private root metadata.
public struct DocumentWriteResult: Codable, Equatable, Hashable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let format: DocumentFormat
    public let operation: DocumentWriteOperation
    public let preview: Bool
    public let applied: Bool
    public let previousRevision: String?
    public let revision: String
    public let byteCount: Int
    public let diff: DocumentWriteDiff
    /// Exact `(st_dev, st_ino)` identity of the committed regular file captured directly from its
    /// open descriptor inside the write transaction (`nil` for previews or JSON-decoded wire results).
    /// Omitted from `Codable` encoding so host filesystem identifiers are never exposed over MCP.
    public let filesystemIdentity: FilesystemIdentity?
    /// The regular file revalidated just before this commit. App-only, like the
    /// new file's identity. Decoded and preview results have no such evidence.
    package internal(set) var replacedIdentity: FilesystemIdentity?
    /// Write counters of the committed file, set only by a change. Never encoded, like the identity.
    var fileVersion: DocumentFileVersion?

    public init(
        libraryID: UUID,
        path: String,
        format: DocumentFormat,
        operation: DocumentWriteOperation,
        preview: Bool,
        applied: Bool,
        previousRevision: String?,
        revision: String,
        byteCount: Int,
        diff: DocumentWriteDiff,
        filesystemIdentity: FilesystemIdentity? = nil
    ) {
        self.libraryID = libraryID
        self.path = path
        self.format = format
        self.operation = operation
        self.preview = preview
        self.applied = applied
        self.previousRevision = previousRevision
        self.revision = revision
        self.byteCount = byteCount
        self.diff = diff
        self.filesystemIdentity = filesystemIdentity
    }

    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case format
        case operation
        case preview
        case applied
        case previousRevision = "previous_revision"
        case revision
        case byteCount = "byte_count"
        case diff
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.libraryID = try container.decode(UUID.self, forKey: .libraryID)
        self.path = try container.decode(String.self, forKey: .path)
        self.format = try container.decode(DocumentFormat.self, forKey: .format)
        self.operation = try container.decode(DocumentWriteOperation.self, forKey: .operation)
        self.preview = try container.decode(Bool.self, forKey: .preview)
        self.applied = try container.decode(Bool.self, forKey: .applied)
        self.previousRevision = try container.decodeIfPresent(String.self, forKey: .previousRevision)
        self.revision = try container.decode(String.self, forKey: .revision)
        self.byteCount = try container.decode(Int.self, forKey: .byteCount)
        self.diff = try container.decode(DocumentWriteDiff.self, forKey: .diff)
        self.filesystemIdentity = nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(libraryID, forKey: .libraryID)
        try container.encode(path, forKey: .path)
        try container.encode(format, forKey: .format)
        try container.encode(operation, forKey: .operation)
        try container.encode(preview, forKey: .preview)
        try container.encode(applied, forKey: .applied)
        try container.encodeIfPresent(previousRevision, forKey: .previousRevision)
        try container.encode(revision, forKey: .revision)
        try container.encode(byteCount, forKey: .byteCount)
        try container.encode(diff, forKey: .diff)
    }
}

/// Categorizes why a write conflict occurred.
public enum DocumentWriteConflictReason: String, Codable, Equatable, Hashable, Sendable {
    case revisionMismatch = "revision_mismatch"
    case alreadyExists = "already_exists"
    case changedBeforeCommit = "changed_before_commit"
}

/// Typed conflict payload carrying the fresh lowercase SHA-256 revision of the current bytes on disk.
public struct DocumentWriteConflict: Codable, Equatable, Hashable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let reason: DocumentWriteConflictReason
    public let expectedRevision: String?
    public let currentRevision: String

    public init(
        libraryID: UUID,
        path: String,
        reason: DocumentWriteConflictReason,
        expectedRevision: String?,
        currentRevision: String
    ) {
        self.libraryID = libraryID
        self.path = path
        self.reason = reason
        self.expectedRevision = expectedRevision
        self.currentRevision = currentRevision
    }

    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case reason
        case expectedRevision = "expected_revision"
        case currentRevision = "current_revision"
    }
}

/// Typed errors produced by document writes.
/// Every case and `errorDescription` strictly avoids leaking host filesystem paths or private root metadata.
public enum DocumentWriteError: Error, LocalizedError, Equatable, Sendable {
    case conflict(DocumentWriteConflict)
    case invalidPath(reason: String)
    case excludedPath(path: String)
    case symlinkNotAllowed(path: String)
    case unsupportedFileType(path: String)
    case invalidOperation(reason: String)
    case fileNotFound(path: String)
    case invalidFileType(path: String)
    case inputTooLarge(actualBytes: Int, limitBytes: Int)
    case invalidSectionRange(sectionID: String)
    case libraryUnavailable(libraryID: UUID)
    case rootIdentityChanged(libraryID: UUID)
    case lockTimeout(path: String)
    case ioFailure(operation: String, errno: Int32)

    public var errorDescription: String? {
        switch self {
        case .conflict(let conflict):
            switch conflict.reason {
            case .alreadyExists:
                return "Document already exists at \(conflict.path) (current revision: \(conflict.currentRevision))."
            case .revisionMismatch:
                return "Revision conflict for \(conflict.path); reread current revision \(conflict.currentRevision) before retrying."
            case .changedBeforeCommit:
                return "Document \(conflict.path) changed before commit; reread current revision \(conflict.currentRevision) before retrying."
            }
        case .invalidPath(let reason):
            return "Invalid relative document path: \(reason)"
        case .excludedPath(let path):
            return "Document path is hidden or excluded by library policy: \(path)"
        case .symlinkNotAllowed(let path):
            return "Symbolic links are not allowed along document path: \(path)"
        case .unsupportedFileType(let path):
            return "Only Markdown and HTML files are supported: \(path)"
        case .invalidOperation(let reason):
            return "Invalid write operation: \(reason)"
        case .fileNotFound(let path):
            return "Document does not exist: \(path)"
        case .invalidFileType(let path):
            return "Target or ancestor is not a valid file or directory: \(path)"
        case .inputTooLarge(let actualBytes, let limitBytes):
            return "Document payload exceeds write size limit (\(actualBytes) > \(limitBytes) bytes)."
        case .invalidSectionRange(let sectionID):
            return "Resolved section range is out of bounds or invalid for section \(sectionID)."
        case .libraryUnavailable(let libraryID):
            return "Library \(libraryID.uuidString) is currently unavailable."
        case .rootIdentityChanged(let libraryID):
            return "Library \(libraryID.uuidString) root identity changed before commit."
        case .lockTimeout(let path):
            return "Timed out waiting for concurrent write lock on \(path)."
        case .ioFailure(let operation, let code):
            return "Filesystem error during \(operation) (errno \(code))."
        }
    }
}
