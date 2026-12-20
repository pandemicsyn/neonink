import Foundation

/// UTF-16 selection range in LF-normalized editor text (TextKit 2 / `NSTextView` coordinates).
public struct EditorSelection: Codable, Equatable, Hashable, Sendable {
    public let location: Int
    public let length: Int

    public init(location: Int = 0, length: Int = 0) {
        self.location = max(0, location)
        self.length = max(0, length)
    }

    public init(nsRange: NSRange) {
        if nsRange.location == NSNotFound {
            self.location = 0
            self.length = 0
        } else {
            self.location = max(0, nsRange.location)
            self.length = max(0, nsRange.length)
        }
    }

    public var nsRange: NSRange {
        NSRange(location: location, length: length)
    }

    /// Clamps `location` and `length` so the resulting selection lies within `0...utf16Length`.
    public func clamped(toUTF16Length utf16Length: Int) -> EditorSelection {
        let boundedTotal = max(0, utf16Length)
        let safeLocation = min(max(0, location), boundedTotal)
        let safeLength = min(max(0, length), boundedTotal - safeLocation)
        return EditorSelection(location: safeLocation, length: safeLength)
    }

    private enum CodingKeys: String, CodingKey {
        case location
        case length
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedLocation = try container.decode(Int.self, forKey: .location)
        let decodedLength = try container.decode(Int.self, forKey: .length)
        guard decodedLocation >= 0, decodedLength >= 0 else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "EditorSelection location and length must be non-negative."
                )
            )
        }
        self.location = decodedLocation
        self.length = decodedLength
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(location, forKey: .location)
        try container.encode(length, forKey: .length)
    }
}

/// Durable, recoverable unsaved editor draft persisted outside user libraries.
/// Carries exact base bytes and SHA-256 revision alongside the LF-normalized edited text,
/// UTF-16 selection, encoding profile, timestamps, monotonic version, and optional file identity.
public struct EditorDraft: Codable, Equatable, Sendable {
    public static let currentSchemaVersion: Int = 1

    public let schemaVersion: Int
    public let documentID: DocumentID
    /// Exact raw bytes read from disk when this editing base was established.
    public let baseRawData: Data
    /// Lowercase 64-character SHA-256 hex digest of `baseRawData`.
    public let baseRevision: String
    /// Source encoding profile decoded from `baseRawData`.
    public let encodingProfile: SourceEncodingProfile
    /// Current LF-normalized editor text.
    public let editedText: String
    /// Last known UTF-16 selection inside `editedText`.
    public let selection: EditorSelection
    /// Monotonically increasing version (`>= 1`) used to reject stale saves and deletes.
    public let version: UInt64
    /// Timestamp when this draft lineage was first created.
    public let createdAt: Date
    /// Timestamp when this draft revision was captured.
    public let updatedAt: Date
    /// Optional filesystem identity (`st_dev`, `st_ino`) of the base file to aid rename recovery.
    public let baseFilesystemIdentity: FilesystemIdentity?
    /// Previous `DocumentID` if this draft was relocated following an external rename.
    public let relocatedFrom: DocumentID?

    public init(
        documentID: DocumentID,
        baseRawData: Data,
        baseRevision: String? = nil,
        encodingProfile: SourceEncodingProfile? = nil,
        editedText: String,
        selection: EditorSelection = EditorSelection(),
        version: UInt64 = 1,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        baseFilesystemIdentity: FilesystemIdentity? = nil,
        relocatedFrom: DocumentID? = nil,
        schemaVersion: Int = EditorDraft.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.documentID = documentID
        self.baseRawData = baseRawData
        self.baseRevision = baseRevision ?? DocumentRevisionHasher.sha256Hex(data: baseRawData)
        self.encodingProfile = encodingProfile ?? SourceTextCodec.decode(baseRawData)?.profile ?? .defaultUTF8LF
        self.editedText = editedText
        self.selection = selection
        self.version = version
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.baseFilesystemIdentity = baseFilesystemIdentity
        self.relocatedFrom = relocatedFrom
    }

    /// Strictly decodes `baseRawData` via `SourceTextCodec.decode`.
    public func decodeBase() -> (editorText: String, profile: SourceEncodingProfile)? {
        SourceTextCodec.decode(baseRawData)
    }

    /// Re-encodes `editedText` back to raw bytes using a previously decoded `baseEditorText`,
    /// `baseRawData`, and `encodingProfile`, avoiding redundant UTF-8 decoding of `baseRawData`.
    public func encodedBytes(baseEditorText: String) -> Data {
        SourceTextCodec.encode(
            editedText: editedText,
            baseEditorText: baseEditorText,
            baseRawData: baseRawData,
            profile: encodingProfile
        )
    }

    /// Returns `true` when `editedText` differs from a previously decoded `baseEditorText`
    /// at the exact UTF-8 byte level, avoiding redundant UTF-8 decoding of `baseRawData`.
    public func hasUnsavedTextChanges(againstBaseEditorText baseEditorText: String) -> Bool {
        !SourceTextCodec.utf8BytesEqual(editedText, baseEditorText)
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case documentID
        case baseRawData
        case baseRevision
        case encodingProfile
        case editedText
        case selection
        case version
        case createdAt
        case updatedAt
        case baseSystemNumber
        case baseFileNumber
        case relocatedFrom
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        self.documentID = try container.decode(DocumentID.self, forKey: .documentID)
        self.baseRawData = try container.decode(Data.self, forKey: .baseRawData)
        self.baseRevision = try container.decode(String.self, forKey: .baseRevision)
        self.encodingProfile = try container.decode(SourceEncodingProfile.self, forKey: .encodingProfile)
        self.editedText = try container.decode(String.self, forKey: .editedText)
        self.selection = try container.decode(EditorSelection.self, forKey: .selection)
        self.version = try container.decode(UInt64.self, forKey: .version)
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        self.relocatedFrom = try container.decodeIfPresent(DocumentID.self, forKey: .relocatedFrom)

        let systemNumber = try container.decodeIfPresent(UInt64.self, forKey: .baseSystemNumber)
        let fileNumber = try container.decodeIfPresent(UInt64.self, forKey: .baseFileNumber)
        switch (systemNumber, fileNumber) {
        case (.some(let sys), .some(let file)):
            self.baseFilesystemIdentity = FilesystemIdentity(systemNumber: sys, fileNumber: file)
        case (.none, .none):
            self.baseFilesystemIdentity = nil
        default:
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "Incomplete baseFilesystemIdentity fields."
                )
            )
        }
    }

    struct Metadata: Encodable {
        let draft: EditorDraft
        func encode(to encoder: Encoder) throws {
            try draft.encode(to: encoder, includeBase: false)
        }
    }

    public func encode(to encoder: Encoder) throws {
        try encode(to: encoder, includeBase: true)
    }

    private func encode(to encoder: Encoder, includeBase: Bool) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(documentID, forKey: .documentID)
        if includeBase { try container.encode(baseRawData, forKey: .baseRawData) }
        try container.encode(baseRevision, forKey: .baseRevision)
        try container.encode(encodingProfile, forKey: .encodingProfile)
        try container.encode(editedText, forKey: .editedText)
        try container.encode(selection, forKey: .selection)
        try container.encode(version, forKey: .version)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        if let identity = baseFilesystemIdentity {
            try container.encode(identity.systemNumber, forKey: .baseSystemNumber)
            try container.encode(identity.fileNumber, forKey: .baseFileNumber)
        }
        try container.encodeIfPresent(relocatedFrom, forKey: .relocatedFrom)
    }
}

/// Reason a persisted or proposed draft record failed validation.
public enum EditorDraftInvalidReason: Equatable, Hashable, Sendable {
    case nonRegularFile
    case fileTooLarge(actualBytes: Int64, maxBytes: Int)
    case unreadableFile(String)
    case corruptedJSON
    case unsupportedSchemaVersion(found: Int, supported: Int)
    case invalidDocumentID
    case documentIDMismatch
    case invalidVersion
    case baseRevisionMismatch
    case invalidBaseUTF8
}

/// Strict load outcome for a single `DocumentID` in `EditorDraftStore`.
public enum EditorDraftLoadResult: Equatable, Sendable {
    case loaded(EditorDraft)
    case missing
    case invalid(EditorDraftInvalidReason)
}

/// Relationship between a recoverable draft's `baseRevision` and the file currently on disk.
public enum EditorDraftDiskRelation: Equatable, Sendable {
    case matchesBase
    case externallyModified(currentDiskRevision: String)
    case missingOnDisk
}

/// High-level restore classification for opening or reconciling a document with `EditorDraftStore`.
public enum EditorDraftRestoreOutcome: Equatable, Sendable {
    /// No recoverable draft exists for this document or any unambiguous rename source.
    case none
    /// A valid draft exists directly at the requested `DocumentID`.
    case found(draft: EditorDraft, diskRelation: EditorDraftDiskRelation)
    /// No draft exists at the requested `DocumentID`, but a valid draft matched a prior path
    /// via explicit `renamedFrom` or unambiguous `baseFilesystemIdentity` in the same library.
    case foundRenamed(draft: EditorDraft, from: DocumentID, diskRelation: EditorDraftDiskRelation)
    /// A record exists on disk at the requested `DocumentID` (or `renamedFrom`) but failed validation.
    case invalidRecord(EditorDraftInvalidReason)
}

/// Outcome of `EditorDraftStore.save(_:)`.
public enum EditorDraftSaveOutcome: Equatable, Sendable {
    case saved(EditorDraft)
    case ignoredStale(currentVersion: UInt64)
}

/// Outcome of `EditorDraftStore.discard(for:upToVersion:)`.
public enum EditorDraftDiscardOutcome: Equatable, Sendable {
    case discarded(previousVersion: UInt64?)
    case notFound
    case ignoredStale(currentVersion: UInt64)
}

/// Outcome of relocating a draft after an external rename.
public enum EditorDraftRelocateOutcome: Equatable, Sendable {
    case relocated(EditorDraft)
    case sourceNotFound
    case destinationAlreadyHasDraft(existing: EditorDraft)
    case invalidSourceRecord(EditorDraftInvalidReason)
}

/// Errors thrown by mutating operations on `EditorDraftStore`.
public enum EditorDraftStoreError: Error, Equatable, Sendable {
    case invalidDraft(EditorDraftInvalidReason)
    case unsafeStorageDirectory(path: String)
    case unsafeTargetFile(path: String)
    case persistenceFailed(operation: String, underlyingDescription: String)
}
