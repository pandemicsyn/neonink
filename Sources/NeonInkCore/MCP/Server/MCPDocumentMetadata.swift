import Foundation

public struct MCPGetMetadataRequest: Equatable, Sendable {
    public let libraryID: UUID
    public let path: String

    public init(libraryID: UUID, path: String) {
        self.libraryID = libraryID
        self.path = path
    }
}

/// Missing arrays mean that the document is not available locally. Empty arrays
/// mean the document was read and contained no recognized tags or aliases.
public struct MCPGetMetadataResponse: Codable, Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let format: DocumentFormat
    public let availability: MCPDocumentAvailability
    public let noteURL: URL?
    public let title: String?
    public let revision: String?
    public let sizeBytes: Int?
    public let modifiedAt: Date?
    public let tags: [String]?
    public let aliases: [String]?
    public let truncated: Bool

    public init(
        libraryID: UUID, path: String, format: DocumentFormat, availability: MCPDocumentAvailability,
        noteURL: URL? = nil, title: String? = nil, revision: String? = nil,
        sizeBytes: Int? = nil, modifiedAt: Date? = nil, tags: [String]? = nil, aliases: [String]? = nil,
        truncated: Bool = false
    ) {
        self.libraryID = libraryID
        self.path = path
        self.format = format
        self.availability = availability
        self.noteURL = noteURL
        self.title = title
        self.revision = revision
        self.sizeBytes = sizeBytes
        self.modifiedAt = modifiedAt
        self.tags = tags
        self.aliases = aliases
        self.truncated = truncated
    }

    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path, format, availability
        case noteURL = "note_url"
        case title, revision
        case sizeBytes = "size_bytes"
        case modifiedAt = "modified_at"
        case tags, aliases, truncated
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(encodeCanonicalUUID(libraryID), forKey: .libraryID)
        try container.encode(path, forKey: .path)
        try container.encode(format, forKey: .format)
        try container.encode(availability, forKey: .availability)
        try container.encodeIfPresent(noteURL, forKey: .noteURL)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(revision, forKey: .revision)
        try container.encodeIfPresent(sizeBytes, forKey: .sizeBytes)
        try container.encodeIfPresent(modifiedAt, forKey: .modifiedAt)
        try container.encodeIfPresent(tags, forKey: .tags)
        try container.encodeIfPresent(aliases, forKey: .aliases)
        try container.encode(truncated, forKey: .truncated)
    }
}
