import Foundation

public enum MCPToolName: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case listLibraries = "list_libraries"
    case listDocuments = "list_documents"
    case listTags = "list_tags"
    case search
    case researchWeb = "research_web"
    case getMetadata = "get_metadata"
    case getOutline = "get_outline"
    case readDocument = "read_document"
    case readSection = "read_section"
    case getBacklinks = "get_backlinks"
    case createDocument = "create_document"
    case updateSection = "update_section"
    case replaceReport = "replace_report"
    case requestReview = "request_review"
    case getComments = "get_comments"
    case replyToComment = "reply_to_comment"
}

public struct MCPInputLimits: Equatable, Sendable {
    public static let `default` = MCPInputLimits()

    public static let defaultMaxMetaTitleBytes = 160
    public static let defaultMaxMetaMessageBytes = 1000
    public static let defaultMaxMetaAgentBytes = 80
    public static let defaultMaxMetaSessionProviderBytes = 64
    public static let defaultMaxMetaSessionIDBytes = 256
    public static let defaultMaxMetaSessionURLBytes = 512
    public static let defaultCommentsLimit = 50
    public static let defaultMaxCommentsLimit = 100
    public static let defaultMessagesPerThread = 50
    public static let defaultMaxMessagesPerThread = 100
    public static let defaultMaxReplyBodyBytes = 16 * 1024

    public let maxMessageBytes: Int
    public let maxJSONDepth: Int
    public let maxPathBytes: Int
    public let maxQueryBytes: Int
    public let maxSectionIDBytes: Int
    public let maxContentBytes: Int
    public let maxListLimit: Int
    public let maxListOffset: Int
    public let maxSearchLimit: Int
    public let maxBacklinksLimit: Int
    public let maxMetaTitleBytes: Int
    public let maxMetaMessageBytes: Int
    public let maxMetaAgentBytes: Int
    public let maxMetaSessionProviderBytes: Int
    public let maxMetaSessionIDBytes: Int
    public let maxMetaSessionURLBytes: Int
    public let maxCommentsLimit: Int
    public let maxMessagesPerThread: Int
    public let maxReplyBodyBytes: Int

    public init(
        maxMessageBytes: Int = 4 * 1024 * 1024,
        maxJSONDepth: Int = 32,
        maxPathBytes: Int = 1024,
        maxQueryBytes: Int = 512,
        maxSectionIDBytes: Int = 512,
        maxContentBytes: Int = 2 * 1024 * 1024,
        maxListLimit: Int = 500,
        maxListOffset: Int = 100_000,
        maxSearchLimit: Int = 100,
        maxBacklinksLimit: Int = 200,
        maxMetaTitleBytes: Int = MCPInputLimits.defaultMaxMetaTitleBytes,
        maxMetaMessageBytes: Int = MCPInputLimits.defaultMaxMetaMessageBytes,
        maxMetaAgentBytes: Int = MCPInputLimits.defaultMaxMetaAgentBytes,
        maxMetaSessionProviderBytes: Int = MCPInputLimits.defaultMaxMetaSessionProviderBytes,
        maxMetaSessionIDBytes: Int = MCPInputLimits.defaultMaxMetaSessionIDBytes,
        maxMetaSessionURLBytes: Int = MCPInputLimits.defaultMaxMetaSessionURLBytes,
        maxCommentsLimit: Int = MCPInputLimits.defaultMaxCommentsLimit,
        maxMessagesPerThread: Int = MCPInputLimits.defaultMaxMessagesPerThread,
        maxReplyBodyBytes: Int = MCPInputLimits.defaultMaxReplyBodyBytes
    ) {
        self.maxMessageBytes = max(1024, maxMessageBytes)
        self.maxJSONDepth = max(4, maxJSONDepth)
        self.maxPathBytes = max(64, maxPathBytes)
        self.maxQueryBytes = max(32, maxQueryBytes)
        self.maxSectionIDBytes = max(32, maxSectionIDBytes)
        self.maxContentBytes = max(1024, maxContentBytes)
        self.maxListLimit = max(1, maxListLimit)
        self.maxListOffset = max(0, maxListOffset)
        self.maxSearchLimit = max(1, maxSearchLimit)
        self.maxBacklinksLimit = max(1, maxBacklinksLimit)
        self.maxMetaTitleBytes = max(1, maxMetaTitleBytes)
        self.maxMetaMessageBytes = max(1, maxMetaMessageBytes)
        self.maxMetaAgentBytes = max(1, maxMetaAgentBytes)
        self.maxMetaSessionProviderBytes = max(1, maxMetaSessionProviderBytes)
        self.maxMetaSessionIDBytes = max(1, maxMetaSessionIDBytes)
        self.maxMetaSessionURLBytes = max(1, maxMetaSessionURLBytes)
        self.maxCommentsLimit = max(1, maxCommentsLimit)
        self.maxMessagesPerThread = max(1, maxMessagesPerThread)
        self.maxReplyBodyBytes = max(1, maxReplyBodyBytes)
    }

    /// Default per-page thread count for `get_comments`, clamped to `maxCommentsLimit`.
    public var defaultCommentsPageLimit: Int {
        min(Self.defaultCommentsLimit, maxCommentsLimit)
    }

    /// Default per-thread message count for comment responses, clamped to `maxMessagesPerThread`.
    public var defaultMessagesPerThreadLimit: Int {
        min(Self.defaultMessagesPerThread, maxMessagesPerThread)
    }
}

/// Wire-level grant level exposed only for explicitly shared libraries.
/// Private/unshared libraries are never listed or disclosed on the wire.
public enum MCPWireAccessLevel: String, Codable, Equatable, Hashable, Sendable {
    case readOnly = "read_only"
    case readWrite = "read_write"
}

public enum MCPToolErrorCode: String, Codable, Equatable, Hashable, Sendable {
    case invalidArguments = "invalid_arguments"
    case accessDenied = "access_denied"
    case writeAccessRequired = "write_access_required"
    case notFound = "not_found"
    case conflict
    case unsupportedFormat = "unsupported_format"
    case invalidPath = "invalid_path"
    case payloadTooLarge = "payload_too_large"
    case serviceUnavailable = "service_unavailable"
    case internalError = "internal_error"
}

/// Structured, sanitized domain error returned from a tool handler.
/// Never include private root paths or unshared library metadata in `message`.
public struct MCPToolExecutionError: Error, Equatable, Sendable {
    public let code: MCPToolErrorCode
    public let message: String
    public let currentRevision: String?

    public init(
        code: MCPToolErrorCode,
        message: String,
        currentRevision: String? = nil
    ) {
        self.code = code
        self.message = message
        self.currentRevision = currentRevision
    }
}

public struct MCPToolErrorPayload: Codable, Equatable, Sendable {
    public struct Body: Codable, Equatable, Sendable {
        public let code: MCPToolErrorCode
        public let message: String
        public let currentRevision: String?

        private enum CodingKeys: String, CodingKey {
            case code
            case message
            case currentRevision = "current_revision"
        }

        public init(code: MCPToolErrorCode, message: String, currentRevision: String? = nil) {
            self.code = code
            self.message = message
            self.currentRevision = currentRevision
        }
    }

    public let error: Body

    public init(_ executionError: MCPToolExecutionError) {
        self.error = Body(
            code: executionError.code,
            message: executionError.message,
            currentRevision: executionError.currentRevision
        )
    }
}

// MARK: - Wire Helpers

public struct MCPByteRange: Codable, Equatable, Hashable, Sendable {
    public let start: Int
    public let end: Int

    public init(start: Int, end: Int) {
        self.start = start
        self.end = end
    }
}

func encodeCanonicalUUID(_ uuid: UUID) -> String {
    uuid.uuidString.lowercased()
}

func decodeCanonicalUUID<K: CodingKey>(
    from container: KeyedDecodingContainer<K>,
    forKey key: K
) throws -> UUID {
    let raw = try container.decode(String.self, forKey: key)
    guard let uuid = UUID(uuidString: raw) else {
        throw DecodingError.dataCorruptedError(
            forKey: key,
            in: container,
            debugDescription: "Expected a valid UUID string."
        )
    }
    return uuid
}

package func truncateUTF8Scalars(_ text: String, maxBytes: Int) -> (text: String, truncated: Bool) {
    guard maxBytes > 0 else {
        return ("", !text.isEmpty)
    }
    guard text.utf8.count > maxBytes else {
        return (text, false)
    }

    var byteCount = 0
    var endIndex = text.startIndex
    for scalarIndex in text.unicodeScalars.indices {
        let scalar = text.unicodeScalars[scalarIndex]
        let scalarLen = scalar.utf8.count
        if byteCount + scalarLen > maxBytes {
            break
        }
        byteCount += scalarLen
        endIndex = text.unicodeScalars.index(after: scalarIndex)
    }
    return (String(text[..<endIndex]), true)
}

// MARK: - list_libraries

public struct MCPListLibrariesRequest: Equatable, Sendable {
    public init() {}
}

public struct MCPSharedLibrarySummary: Equatable, Hashable, Sendable {
    public let libraryID: UUID
    public let displayName: String
    public let accessLevel: MCPWireAccessLevel

    public init(
        libraryID: UUID,
        displayName: String,
        accessLevel: MCPWireAccessLevel
    ) {
        self.libraryID = libraryID
        self.displayName = displayName
        self.accessLevel = accessLevel
    }
}

extension MCPSharedLibrarySummary: Codable {
    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case displayName = "display_name"
        case accessLevel = "access_level"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.libraryID = try decodeCanonicalUUID(from: container, forKey: .libraryID)
        self.displayName = try container.decode(String.self, forKey: .displayName)
        self.accessLevel = try container.decode(MCPWireAccessLevel.self, forKey: .accessLevel)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(encodeCanonicalUUID(libraryID), forKey: .libraryID)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(accessLevel, forKey: .accessLevel)
    }
}

public struct MCPListLibrariesResponse: Codable, Equatable, Sendable {
    public let libraries: [MCPSharedLibrarySummary]

    public init(libraries: [MCPSharedLibrarySummary]) {
        self.libraries = libraries
    }
}

// MARK: - list_documents

public struct MCPListDocumentsRequest: Equatable, Sendable {
    public let libraryID: UUID
    public let pathPrefix: String?
    public let format: DocumentFormat?
    public let limit: Int
    public let offset: Int

    public init(
        libraryID: UUID,
        pathPrefix: String? = nil,
        format: DocumentFormat? = nil,
        limit: Int = 100,
        offset: Int = 0
    ) {
        self.libraryID = libraryID
        self.pathPrefix = pathPrefix
        self.format = format
        self.limit = limit
        self.offset = offset
    }
}

public struct MCPWireDocumentSummary: Equatable, Hashable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let title: String
    public let format: DocumentFormat
    public let sizeBytes: Int64
    public let modifiedAt: Date?
    public let revision: String?
    public let availability: MCPDocumentAvailability?

    public init(
        libraryID: UUID,
        path: String,
        title: String,
        format: DocumentFormat,
        sizeBytes: Int64,
        modifiedAt: Date? = nil,
        revision: String? = nil,
        availability: MCPDocumentAvailability? = nil
    ) {
        self.libraryID = libraryID
        self.path = path
        self.title = title
        self.format = format
        self.sizeBytes = sizeBytes
        self.modifiedAt = modifiedAt
        self.revision = revision
        self.availability = availability
    }
}

extension MCPWireDocumentSummary: Codable {
    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case title
        case format
        case sizeBytes = "size_bytes"
        case modifiedAt = "modified_at"
        case revision
        case availability
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.libraryID = try decodeCanonicalUUID(from: container, forKey: .libraryID)
        self.path = try container.decode(String.self, forKey: .path)
        self.title = try container.decode(String.self, forKey: .title)
        self.format = try container.decode(DocumentFormat.self, forKey: .format)
        self.sizeBytes = try container.decode(Int64.self, forKey: .sizeBytes)
        self.modifiedAt = try container.decodeIfPresent(Date.self, forKey: .modifiedAt)
        self.revision = try container.decodeIfPresent(String.self, forKey: .revision)
        self.availability = try container.decodeIfPresent(MCPDocumentAvailability.self, forKey: .availability)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(encodeCanonicalUUID(libraryID), forKey: .libraryID)
        try container.encode(path, forKey: .path)
        try container.encode(title, forKey: .title)
        try container.encode(format, forKey: .format)
        try container.encode(sizeBytes, forKey: .sizeBytes)
        try container.encodeIfPresent(modifiedAt, forKey: .modifiedAt)
        try container.encodeIfPresent(revision, forKey: .revision)
        try container.encodeIfPresent(availability, forKey: .availability)
    }
}

public struct MCPListDocumentsResponse: Equatable, Sendable {
    public let libraryID: UUID
    public let documents: [MCPWireDocumentSummary]
    public let totalCount: Int
    public let truncated: Bool
    public let incomplete: Bool

    public init(
        libraryID: UUID,
        documents: [MCPWireDocumentSummary],
        totalCount: Int,
        truncated: Bool,
        incomplete: Bool = false
    ) {
        self.libraryID = libraryID
        self.documents = documents
        self.totalCount = totalCount
        self.truncated = truncated
        self.incomplete = incomplete
    }
}

extension MCPListDocumentsResponse: Codable {
    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case documents
        case totalCount = "total_count"
        case truncated
        case incomplete
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.libraryID = try decodeCanonicalUUID(from: container, forKey: .libraryID)
        self.documents = try container.decode([MCPWireDocumentSummary].self, forKey: .documents)
        self.totalCount = try container.decode(Int.self, forKey: .totalCount)
        self.truncated = try container.decode(Bool.self, forKey: .truncated)
        self.incomplete = try container.decodeIfPresent(Bool.self, forKey: .incomplete) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(encodeCanonicalUUID(libraryID), forKey: .libraryID)
        try container.encode(documents, forKey: .documents)
        try container.encode(totalCount, forKey: .totalCount)
        try container.encode(truncated, forKey: .truncated)
        if incomplete { try container.encode(true, forKey: .incomplete) }
    }
}

// MARK: - list_tags

public struct MCPListTagsRequest: Equatable, Sendable {
    public let libraryID: UUID?
    public let prefix: String?
    public let limit: Int
    public let offset: Int

    public init(libraryID: UUID? = nil, prefix: String? = nil, limit: Int = 100, offset: Int = 0) {
        self.libraryID = libraryID
        self.prefix = prefix
        self.limit = limit
        self.offset = offset
    }
}

public struct MCPTagSummary: Codable, Equatable, Sendable {
    public let path: String
    public let documentCount: Int

    public init(path: String, documentCount: Int) {
        self.path = path
        self.documentCount = documentCount
    }

    private enum CodingKeys: String, CodingKey {
        case path
        case documentCount = "document_count"
    }
}

public struct MCPListTagsResponse: Codable, Equatable, Sendable {
    public let tags: [MCPTagSummary]
    public let totalCount: Int
    public let truncated: Bool
    public let incomplete: Bool

    public init(tags: [MCPTagSummary], totalCount: Int, truncated: Bool, incomplete: Bool) {
        self.tags = tags
        self.totalCount = totalCount
        self.truncated = truncated
        self.incomplete = incomplete
    }

    private enum CodingKeys: String, CodingKey {
        case tags
        case totalCount = "total_count"
        case truncated
        case incomplete
    }
}

// MARK: - search

public struct MCPSearchRequest: Equatable, Sendable {
    public let query: String
    public let libraryID: UUID?
    public let pathPrefix: String?
    public let format: DocumentFormat?
    public let limit: Int

    public init(
        query: String,
        libraryID: UUID? = nil,
        pathPrefix: String? = nil,
        format: DocumentFormat? = nil,
        limit: Int = 20
    ) {
        self.query = query
        self.libraryID = libraryID
        self.pathPrefix = pathPrefix
        self.format = format
        self.limit = limit
    }
}

public struct MCPSearchMatch: Equatable, Hashable, Sendable {
    public let libraryID: UUID
    public let libraryName: String
    public let path: String
    public let title: String
    public let format: DocumentFormat
    public let headingPath: [String]
    public let snippet: String
    public let score: Double?
    public let revision: String?
    public let sectionID: String?
    public let line: Int?

    public init(
        libraryID: UUID,
        libraryName: String,
        path: String,
        title: String,
        format: DocumentFormat,
        headingPath: [String] = [],
        snippet: String,
        score: Double? = nil,
        revision: String? = nil,
        sectionID: String? = nil,
        line: Int? = nil
    ) {
        self.libraryID = libraryID
        self.libraryName = libraryName
        self.path = path
        self.title = title
        self.format = format
        self.headingPath = headingPath
        self.snippet = snippet
        self.score = score
        self.revision = revision
        self.sectionID = sectionID
        self.line = line
    }
}

extension MCPSearchMatch: Codable {
    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case libraryName = "library_name"
        case path
        case title
        case format
        case headingPath = "heading_path"
        case snippet
        case score
        case revision
        case sectionID = "section_id"
        case line
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.libraryID = try decodeCanonicalUUID(from: container, forKey: .libraryID)
        self.libraryName = try container.decode(String.self, forKey: .libraryName)
        self.path = try container.decode(String.self, forKey: .path)
        self.title = try container.decode(String.self, forKey: .title)
        self.format = try container.decode(DocumentFormat.self, forKey: .format)
        self.headingPath = try container.decode([String].self, forKey: .headingPath)
        self.snippet = try container.decode(String.self, forKey: .snippet)
        self.score = try container.decodeIfPresent(Double.self, forKey: .score)
        self.revision = try container.decodeIfPresent(String.self, forKey: .revision)
        self.sectionID = try container.decodeIfPresent(String.self, forKey: .sectionID)
        self.line = try container.decodeIfPresent(Int.self, forKey: .line)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(encodeCanonicalUUID(libraryID), forKey: .libraryID)
        try container.encode(libraryName, forKey: .libraryName)
        try container.encode(path, forKey: .path)
        try container.encode(title, forKey: .title)
        try container.encode(format, forKey: .format)
        try container.encode(headingPath, forKey: .headingPath)
        try container.encode(snippet, forKey: .snippet)
        try container.encodeIfPresent(score, forKey: .score)
        try container.encodeIfPresent(revision, forKey: .revision)
        try container.encodeIfPresent(sectionID, forKey: .sectionID)
        try container.encodeIfPresent(line, forKey: .line)
    }
}

public struct MCPSearchResponse: Codable, Equatable, Sendable {
    public let query: String
    public let matches: [MCPSearchMatch]
    public let truncated: Bool
    public let incomplete: Bool

    public init(query: String, matches: [MCPSearchMatch], truncated: Bool, incomplete: Bool = false) {
        self.incomplete = incomplete
        self.query = query
        self.matches = matches
        self.truncated = truncated
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(query: container.decode(String.self, forKey: .query),
                      matches: container.decode([MCPSearchMatch].self, forKey: .matches),
                      truncated: container.decode(Bool.self, forKey: .truncated),
                      incomplete: container.decodeIfPresent(Bool.self, forKey: .incomplete) ?? false)
    }
}

// MARK: - get_outline

public struct MCPGetOutlineRequest: Equatable, Sendable {
    public let libraryID: UUID
    public let path: String

    public init(libraryID: UUID, path: String) {
        self.libraryID = libraryID
        self.path = path
    }
}

public struct MCPWireOutlineSection: Codable, Equatable, Hashable, Sendable {
    public let sectionID: String
    public let level: Int
    public let title: String
    public let headingPath: [String]
    public let occurrence: Int
    public let byteRange: MCPByteRange
    public let line: Int?
    public let endLine: Int?
    public let preview: String?

    private enum CodingKeys: String, CodingKey {
        case sectionID = "section_id"
        case level
        case title
        case headingPath = "heading_path"
        case occurrence
        case byteRange = "byte_range"
        case line
        case endLine = "end_line"
        case preview
    }

    public init(
        sectionID: String,
        level: Int,
        title: String,
        headingPath: [String],
        occurrence: Int = 1,
        byteRange: MCPByteRange,
        line: Int? = nil,
        endLine: Int? = nil,
        preview: String? = nil
    ) {
        self.sectionID = sectionID
        self.level = level
        self.title = title
        self.headingPath = headingPath
        self.occurrence = occurrence
        self.byteRange = byteRange
        self.line = line
        self.endLine = endLine
        self.preview = preview
    }
}

public struct MCPGetOutlineResponse: Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let format: DocumentFormat
    public let revision: String
    public let sections: [MCPWireOutlineSection]

    public init(
        libraryID: UUID,
        path: String,
        format: DocumentFormat,
        revision: String,
        sections: [MCPWireOutlineSection]
    ) {
        self.libraryID = libraryID
        self.path = path
        self.format = format
        self.revision = revision
        self.sections = sections
    }
}

extension MCPGetOutlineResponse: Codable {
    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case format
        case revision
        case sections
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.libraryID = try decodeCanonicalUUID(from: container, forKey: .libraryID)
        self.path = try container.decode(String.self, forKey: .path)
        self.format = try container.decode(DocumentFormat.self, forKey: .format)
        self.revision = try container.decode(String.self, forKey: .revision)
        self.sections = try container.decode([MCPWireOutlineSection].self, forKey: .sections)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(encodeCanonicalUUID(libraryID), forKey: .libraryID)
        try container.encode(path, forKey: .path)
        try container.encode(format, forKey: .format)
        try container.encode(revision, forKey: .revision)
        try container.encode(sections, forKey: .sections)
    }
}

// MARK: - read_document

public struct MCPReadDocumentRequest: Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let maxBytes: Int?

    public init(libraryID: UUID, path: String, maxBytes: Int? = nil) {
        self.libraryID = libraryID
        self.path = path
        self.maxBytes = maxBytes
    }
}

public struct MCPReadDocumentResponse: Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let format: DocumentFormat
    public let revision: String
    public let content: String
    public let byteCount: Int
    public let truncated: Bool

    public init(
        libraryID: UUID,
        path: String,
        format: DocumentFormat,
        revision: String,
        content: String,
        byteCount: Int,
        truncated: Bool
    ) {
        self.libraryID = libraryID
        self.path = path
        self.format = format
        self.revision = revision
        self.content = content
        self.byteCount = byteCount
        self.truncated = truncated
    }
}

extension MCPReadDocumentResponse: Codable {
    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case format
        case revision
        case content
        case byteCount = "byte_count"
        case truncated
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.libraryID = try decodeCanonicalUUID(from: container, forKey: .libraryID)
        self.path = try container.decode(String.self, forKey: .path)
        self.format = try container.decode(DocumentFormat.self, forKey: .format)
        self.revision = try container.decode(String.self, forKey: .revision)
        self.content = try container.decode(String.self, forKey: .content)
        self.byteCount = try container.decode(Int.self, forKey: .byteCount)
        self.truncated = try container.decode(Bool.self, forKey: .truncated)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(encodeCanonicalUUID(libraryID), forKey: .libraryID)
        try container.encode(path, forKey: .path)
        try container.encode(format, forKey: .format)
        try container.encode(revision, forKey: .revision)
        try container.encode(content, forKey: .content)
        try container.encode(byteCount, forKey: .byteCount)
        try container.encode(truncated, forKey: .truncated)
    }
}

// MARK: - read_section

public struct MCPReadSectionRequest: Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let sectionID: String
    public let expectedRevision: String?

    public init(
        libraryID: UUID,
        path: String,
        sectionID: String,
        expectedRevision: String? = nil
    ) {
        self.libraryID = libraryID
        self.path = path
        self.sectionID = sectionID
        self.expectedRevision = expectedRevision
    }
}

public struct MCPReadSectionResponse: Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let format: DocumentFormat
    public let revision: String
    public let sectionID: String
    public let level: Int
    public let title: String
    public let headingPath: [String]
    public let content: String
    public let byteRange: MCPByteRange

    public init(
        libraryID: UUID,
        path: String,
        format: DocumentFormat,
        revision: String,
        sectionID: String,
        level: Int,
        title: String,
        headingPath: [String],
        content: String,
        byteRange: MCPByteRange
    ) {
        self.libraryID = libraryID
        self.path = path
        self.format = format
        self.revision = revision
        self.sectionID = sectionID
        self.level = level
        self.title = title
        self.headingPath = headingPath
        self.content = content
        self.byteRange = byteRange
    }
}

extension MCPReadSectionResponse: Codable {
    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case format
        case revision
        case sectionID = "section_id"
        case level
        case title
        case headingPath = "heading_path"
        case content
        case byteRange = "byte_range"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.libraryID = try decodeCanonicalUUID(from: container, forKey: .libraryID)
        self.path = try container.decode(String.self, forKey: .path)
        self.format = try container.decode(DocumentFormat.self, forKey: .format)
        self.revision = try container.decode(String.self, forKey: .revision)
        self.sectionID = try container.decode(String.self, forKey: .sectionID)
        self.level = try container.decode(Int.self, forKey: .level)
        self.title = try container.decode(String.self, forKey: .title)
        self.headingPath = try container.decode([String].self, forKey: .headingPath)
        self.content = try container.decode(String.self, forKey: .content)
        self.byteRange = try container.decode(MCPByteRange.self, forKey: .byteRange)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(encodeCanonicalUUID(libraryID), forKey: .libraryID)
        try container.encode(path, forKey: .path)
        try container.encode(format, forKey: .format)
        try container.encode(revision, forKey: .revision)
        try container.encode(sectionID, forKey: .sectionID)
        try container.encode(level, forKey: .level)
        try container.encode(title, forKey: .title)
        try container.encode(headingPath, forKey: .headingPath)
        try container.encode(content, forKey: .content)
        try container.encode(byteRange, forKey: .byteRange)
    }
}

// MARK: - get_backlinks

public struct MCPGetBacklinksRequest: Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let limit: Int

    public init(libraryID: UUID, path: String, limit: Int = 50) {
        self.libraryID = libraryID
        self.path = path
        self.limit = limit
    }
}

public struct MCPBacklinkItem: Equatable, Hashable, Sendable {
    public let libraryID: UUID
    public let sourcePath: String
    public let sourceTitle: String
    public let linkText: String?
    public let context: String?
    public let sourceRevision: String?
    public let references: [MCPBacklinkReference]
    public let referencesTruncated: Bool

    public init(
        libraryID: UUID,
        sourcePath: String,
        sourceTitle: String,
        linkText: String? = nil,
        context: String? = nil,
        sourceRevision: String? = nil,
        references: [MCPBacklinkReference] = [],
        referencesTruncated: Bool = false
    ) {
        self.libraryID = libraryID
        self.sourcePath = sourcePath
        self.sourceTitle = sourceTitle
        self.linkText = linkText
        self.context = context
        self.sourceRevision = sourceRevision
        self.references = references
        self.referencesTruncated = referencesTruncated
    }
}

extension MCPBacklinkItem: Codable {
    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case sourcePath = "source_path"
        case sourceTitle = "source_title"
        case linkText = "link_text"
        case context
        case sourceRevision = "source_revision"
        case references
        case referencesTruncated = "references_truncated"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.libraryID = try decodeCanonicalUUID(from: container, forKey: .libraryID)
        self.sourcePath = try container.decode(String.self, forKey: .sourcePath)
        self.sourceTitle = try container.decode(String.self, forKey: .sourceTitle)
        self.linkText = try container.decodeIfPresent(String.self, forKey: .linkText)
        self.context = try container.decodeIfPresent(String.self, forKey: .context)
        self.sourceRevision = try container.decodeIfPresent(String.self, forKey: .sourceRevision)
        self.references = try container.decodeIfPresent([MCPBacklinkReference].self, forKey: .references) ?? []
        self.referencesTruncated = try container.decodeIfPresent(Bool.self, forKey: .referencesTruncated) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(encodeCanonicalUUID(libraryID), forKey: .libraryID)
        try container.encode(sourcePath, forKey: .sourcePath)
        try container.encode(sourceTitle, forKey: .sourceTitle)
        try container.encodeIfPresent(linkText, forKey: .linkText)
        try container.encodeIfPresent(context, forKey: .context)
        try container.encodeIfPresent(sourceRevision, forKey: .sourceRevision)
        try container.encode(references, forKey: .references)
        try container.encode(referencesTruncated, forKey: .referencesTruncated)
    }
}

public struct MCPGetBacklinksResponse: Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let backlinks: [MCPBacklinkItem]
    public let truncated: Bool
    public let targetRevision: String?
    public let incomplete: Bool

    public init(
        libraryID: UUID,
        path: String,
        backlinks: [MCPBacklinkItem],
        truncated: Bool,
        targetRevision: String? = nil,
        incomplete: Bool = false
    ) {
        self.libraryID = libraryID
        self.path = path
        self.backlinks = backlinks
        self.truncated = truncated
        self.targetRevision = targetRevision
        self.incomplete = incomplete
    }
}

extension MCPGetBacklinksResponse: Codable {
    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case backlinks
        case truncated
        case targetRevision = "target_revision"
        case incomplete
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.libraryID = try decodeCanonicalUUID(from: container, forKey: .libraryID)
        self.path = try container.decode(String.self, forKey: .path)
        self.backlinks = try container.decode([MCPBacklinkItem].self, forKey: .backlinks)
        self.truncated = try container.decode(Bool.self, forKey: .truncated)
        self.targetRevision = try container.decodeIfPresent(String.self, forKey: .targetRevision)
        self.incomplete = try container.decodeIfPresent(Bool.self, forKey: .incomplete) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(encodeCanonicalUUID(libraryID), forKey: .libraryID)
        try container.encode(path, forKey: .path)
        try container.encode(backlinks, forKey: .backlinks)
        try container.encode(truncated, forKey: .truncated)
        try container.encodeIfPresent(targetRevision, forKey: .targetRevision)
        try container.encode(incomplete, forKey: .incomplete)
    }
}

// MARK: - Write Requests & Response (create_document, update_section, replace_report)

public struct MCPCreateDocumentRequest: Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let content: String
    /// Defaults to `true`. Callers must explicitly pass `preview: false` to commit changes.
    public let preview: Bool
    public let meta: ReviewSubmissionMetadata?

    public init(
        libraryID: UUID,
        path: String,
        content: String,
        preview: Bool = true,
        meta: ReviewSubmissionMetadata? = nil
    ) {
        self.libraryID = libraryID
        self.path = path
        self.content = content
        self.preview = preview
        self.meta = meta
    }
}

public struct MCPUpdateSectionRequest: Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let expectedRevision: String
    public let sectionID: String
    public let content: String
    /// Defaults to `true`. Callers must explicitly pass `preview: false` to commit changes.
    public let preview: Bool
    public let meta: ReviewSubmissionMetadata?

    public init(
        libraryID: UUID,
        path: String,
        expectedRevision: String,
        sectionID: String,
        content: String,
        preview: Bool = true,
        meta: ReviewSubmissionMetadata? = nil
    ) {
        self.libraryID = libraryID
        self.path = path
        self.expectedRevision = expectedRevision
        self.sectionID = sectionID
        self.content = content
        self.preview = preview
        self.meta = meta
    }
}

public struct MCPReplaceReportRequest: Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let expectedRevision: String
    public let content: String
    /// Defaults to `true`. Callers must explicitly pass `preview: false` to commit changes.
    public let preview: Bool
    public let meta: ReviewSubmissionMetadata?

    public init(
        libraryID: UUID,
        path: String,
        expectedRevision: String,
        content: String,
        preview: Bool = true,
        meta: ReviewSubmissionMetadata? = nil
    ) {
        self.libraryID = libraryID
        self.path = path
        self.expectedRevision = expectedRevision
        self.content = content
        self.preview = preview
        self.meta = meta
    }
}

public struct MCPWriteResponse: Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let format: DocumentFormat
    public let applied: Bool
    public let preview: Bool
    public let previousRevision: String?
    public let resultingRevision: String
    public let diff: String
    public let byteCount: Int
    public let reviewQueued: Bool?
    public let reviewWarning: String?

    public init(
        libraryID: UUID,
        path: String,
        format: DocumentFormat,
        applied: Bool,
        preview: Bool,
        previousRevision: String?,
        resultingRevision: String,
        diff: String,
        byteCount: Int,
        reviewQueued: Bool? = nil,
        reviewWarning: String? = nil
    ) {
        self.libraryID = libraryID
        self.path = path
        self.format = format
        self.applied = applied
        self.preview = preview
        self.previousRevision = previousRevision
        self.resultingRevision = resultingRevision
        self.diff = diff
        self.byteCount = byteCount
        self.reviewQueued = reviewQueued
        self.reviewWarning = reviewWarning
    }
}

extension MCPWriteResponse: Codable {
    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case format
        case applied
        case preview
        case previousRevision = "previous_revision"
        case resultingRevision = "resulting_revision"
        case diff
        case byteCount = "byte_count"
        case reviewQueued = "review_queued"
        case reviewWarning = "review_warning"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.libraryID = try decodeCanonicalUUID(from: container, forKey: .libraryID)
        self.path = try container.decode(String.self, forKey: .path)
        self.format = try container.decode(DocumentFormat.self, forKey: .format)
        self.applied = try container.decode(Bool.self, forKey: .applied)
        self.preview = try container.decode(Bool.self, forKey: .preview)
        self.previousRevision = try container.decodeIfPresent(String.self, forKey: .previousRevision)
        self.resultingRevision = try container.decode(String.self, forKey: .resultingRevision)
        self.diff = try container.decode(String.self, forKey: .diff)
        self.byteCount = try container.decode(Int.self, forKey: .byteCount)
        self.reviewQueued = try container.decodeIfPresent(Bool.self, forKey: .reviewQueued)
        self.reviewWarning = try container.decodeIfPresent(String.self, forKey: .reviewWarning)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(encodeCanonicalUUID(libraryID), forKey: .libraryID)
        try container.encode(path, forKey: .path)
        try container.encode(format, forKey: .format)
        try container.encode(applied, forKey: .applied)
        try container.encode(preview, forKey: .preview)
        try container.encode(previousRevision, forKey: .previousRevision)
        try container.encode(resultingRevision, forKey: .resultingRevision)
        try container.encode(diff, forKey: .diff)
        try container.encode(byteCount, forKey: .byteCount)
        try container.encodeIfPresent(reviewQueued, forKey: .reviewQueued)
        try container.encodeIfPresent(reviewWarning, forKey: .reviewWarning)
    }
}

// MARK: - request_review

public struct MCPRequestReviewRequest: Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let expectedRevision: String
    public let meta: ReviewSubmissionMetadata?

    public init(
        libraryID: UUID,
        path: String,
        expectedRevision: String,
        meta: ReviewSubmissionMetadata? = nil
    ) {
        self.libraryID = libraryID
        self.path = path
        self.expectedRevision = expectedRevision
        self.meta = meta
    }
}

public struct MCPRequestReviewResponse: Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let format: DocumentFormat
    public let revision: String
    public let created: Bool
    public let status: String

    public init(
        libraryID: UUID,
        path: String,
        format: DocumentFormat,
        revision: String,
        created: Bool,
        status: String = "pending"
    ) {
        self.libraryID = libraryID
        self.path = path
        self.format = format
        self.revision = revision
        self.created = created
        self.status = status
    }
}

extension MCPRequestReviewResponse: Codable {
    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case format
        case revision
        case created
        case status
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.libraryID = try decodeCanonicalUUID(from: container, forKey: .libraryID)
        self.path = try container.decode(String.self, forKey: .path)
        self.format = try container.decode(DocumentFormat.self, forKey: .format)
        self.revision = try container.decode(String.self, forKey: .revision)
        self.created = try container.decode(Bool.self, forKey: .created)
        self.status = try container.decode(String.self, forKey: .status)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(encodeCanonicalUUID(libraryID), forKey: .libraryID)
        try container.encode(path, forKey: .path)
        try container.encode(format, forKey: .format)
        try container.encode(revision, forKey: .revision)
        try container.encode(created, forKey: .created)
        try container.encode(status, forKey: .status)
    }
}

// MARK: - Strict Wire Argument Validation

public struct MCPArgumentValidationError: Error, Equatable, Sendable {
    public let code: MCPToolErrorCode
    public let message: String

    public init(_ message: String, code: MCPToolErrorCode = .invalidArguments) {
        self.code = code
        self.message = message
    }
}

public enum MCPAllowedFormats: Sendable {
    case markdownOrHTML
    case markdownOnly
    case htmlOnly
}

public enum MCPArgumentValidator {
    /// Checks whether `value` is a lowercase 64-character hexadecimal SHA-256 digest.
    public static func isValidRevision(_ value: String) -> Bool {
        DocumentRevisionHasher.isValidRevision(value)
    }

    public static func validateAllowedKeys(
        _ arguments: [String: MCPJSONValue],
        allowed: Set<String>
    ) throws {
        let unknown = arguments.keys.filter { !allowed.contains($0) }.sorted()
        if let first = unknown.first {
            throw MCPArgumentValidationError("Unknown argument: '\(first)'.")
        }
    }

    public static func requiredUUID(
        _ key: String,
        in arguments: [String: MCPJSONValue]
    ) throws -> UUID {
        guard let raw = arguments[key] else {
            throw MCPArgumentValidationError("Missing required argument '\(key)'.")
        }
        guard case .string(let stringValue) = raw,
              let uuid = UUID(uuidString: stringValue) else {
            throw MCPArgumentValidationError("Argument '\(key)' must be a valid UUID string.")
        }
        return uuid
    }

    public static func optionalUUID(
        _ key: String,
        in arguments: [String: MCPJSONValue]
    ) throws -> UUID? {
        guard let raw = arguments[key], raw != .null else {
            return nil
        }
        guard case .string(let stringValue) = raw,
              let uuid = UUID(uuidString: stringValue) else {
            throw MCPArgumentValidationError("Argument '\(key)' must be a valid UUID string.")
        }
        return uuid
    }

    public static func requiredRevision(
        _ key: String,
        in arguments: [String: MCPJSONValue]
    ) throws -> String {
        guard let raw = arguments[key] else {
            throw MCPArgumentValidationError("Missing required argument '\(key)'.")
        }
        guard case .string(let value) = raw, isValidRevision(value) else {
            throw MCPArgumentValidationError(
                "Argument '\(key)' must be a lowercase 64-character SHA-256 hex digest."
            )
        }
        return value
    }

    public static func optionalRevision(
        _ key: String,
        in arguments: [String: MCPJSONValue]
    ) throws -> String? {
        guard let raw = arguments[key], raw != .null else {
            return nil
        }
        guard case .string(let value) = raw, isValidRevision(value) else {
            throw MCPArgumentValidationError(
                "Argument '\(key)' must be a lowercase 64-character SHA-256 hex digest."
            )
        }
        return value
    }

    public static func requiredNonEmptyString(
        _ key: String,
        in arguments: [String: MCPJSONValue],
        maxBytes: Int,
        trimCheck: Bool = true
    ) throws -> String {
        guard let raw = arguments[key] else {
            throw MCPArgumentValidationError("Missing required argument '\(key)'.")
        }
        guard case .string(let value) = raw else {
            throw MCPArgumentValidationError("Argument '\(key)' must be a string.")
        }
        return try validateNonEmptyString(value, key: key, maxBytes: maxBytes, trimCheck: trimCheck)
    }

    static func validateNonEmptyString(
        _ value: String,
        key: String,
        maxBytes: Int,
        trimCheck: Bool = true
    ) throws -> String {
        if value.utf8.contains(0) {
            throw MCPArgumentValidationError("Argument '\(key)' must not contain NUL bytes.")
        }
        if value.utf8.count > maxBytes {
            throw MCPArgumentValidationError(
                "Argument '\(key)' exceeds maximum size of \(maxBytes) UTF-8 bytes.",
                code: .payloadTooLarge
            )
        }
        let check = trimCheck ? value.trimmingCharacters(in: .whitespacesAndNewlines) : value
        guard !check.isEmpty else {
            throw MCPArgumentValidationError("Argument '\(key)' must not be empty.")
        }
        return value
    }

    public static func requiredContent(
        _ key: String,
        in arguments: [String: MCPJSONValue],
        maxBytes: Int
    ) throws -> String {
        guard let raw = arguments[key] else {
            throw MCPArgumentValidationError("Missing required argument '\(key)'.")
        }
        guard case .string(let value) = raw else {
            throw MCPArgumentValidationError("Argument '\(key)' must be a string.")
        }
        if value.utf8.contains(0) {
            throw MCPArgumentValidationError("Argument '\(key)' must not contain NUL bytes.")
        }
        if value.utf8.count > maxBytes {
            throw MCPArgumentValidationError(
                "Argument '\(key)' exceeds maximum size of \(maxBytes) UTF-8 bytes.",
                code: .payloadTooLarge
            )
        }
        return value
    }

    public static func requiredDocumentPath(
        _ key: String,
        in arguments: [String: MCPJSONValue],
        allowedFormats: MCPAllowedFormats,
        maxBytes: Int
    ) throws -> String {
        guard let raw = arguments[key] else {
            throw MCPArgumentValidationError("Missing required argument '\(key)'.")
        }
        guard case .string(let value) = raw else {
            throw MCPArgumentValidationError("Argument '\(key)' must be a string.")
        }
        return try validateDocumentPath(
            value,
            key: key,
            allowedFormats: allowedFormats,
            maxBytes: maxBytes
        )
    }

    static func validateDocumentPath(
        _ value: String,
        key: String,
        allowedFormats: MCPAllowedFormats,
        maxBytes: Int
    ) throws -> String {
        if value.utf8.count > maxBytes {
            throw MCPArgumentValidationError(
                "Argument '\(key)' exceeds maximum size of \(maxBytes) UTF-8 bytes.",
                code: .payloadTooLarge
            )
        }
        guard !value.isEmpty else {
            throw MCPArgumentValidationError(
                "Argument '\(key)' must not be empty.",
                code: .invalidPath
            )
        }
        try validateRelativePath(value, allowTrailingSlash: false, key: key)

        let ext = (value as NSString).pathExtension
        guard let format = DocumentFormat.from(fileExtension: ext) else {
            throw MCPArgumentValidationError(
                "Argument '\(key)' must target a Markdown or HTML document.",
                code: .unsupportedFormat
            )
        }

        switch allowedFormats {
        case .markdownOrHTML:
            break
        case .markdownOnly:
            guard format == .markdown else {
                throw MCPArgumentValidationError(
                    "Argument '\(key)' must target a Markdown document.",
                    code: .unsupportedFormat
                )
            }
        case .htmlOnly:
            guard format == .html else {
                throw MCPArgumentValidationError(
                    "Argument '\(key)' must target an HTML document.",
                    code: .unsupportedFormat
                )
            }
        }
        return value
    }

    public static func optionalPathPrefix(
        _ key: String,
        in arguments: [String: MCPJSONValue],
        maxBytes: Int
    ) throws -> String? {
        guard let raw = arguments[key], raw != .null else {
            return nil
        }
        guard case .string(let value) = raw else {
            throw MCPArgumentValidationError("Argument '\(key)' must be a string.")
        }
        if value.utf8.count > maxBytes {
            throw MCPArgumentValidationError(
                "Argument '\(key)' exceeds maximum size of \(maxBytes) UTF-8 bytes.",
                code: .payloadTooLarge
            )
        }
        if value.isEmpty {
            return nil
        }
        try validateRelativePath(value, allowTrailingSlash: true, key: key)
        var normalized = value
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized.isEmpty ? nil : normalized
    }

    public static func optionalFormat(
        _ key: String,
        in arguments: [String: MCPJSONValue]
    ) throws -> DocumentFormat? {
        guard let raw = arguments[key], raw != .null else {
            return nil
        }
        guard case .string(let value) = raw,
              let format = DocumentFormat(rawValue: value) else {
            throw MCPArgumentValidationError(
                "Argument '\(key)' must be 'markdown' or 'html'."
            )
        }
        return format
    }

    public static func optionalBool(
        _ key: String,
        in arguments: [String: MCPJSONValue],
        default defaultValue: Bool
    ) throws -> Bool {
        guard let raw = arguments[key], raw != .null else {
            return defaultValue
        }
        guard case .bool(let value) = raw else {
            throw MCPArgumentValidationError("Argument '\(key)' must be a boolean.")
        }
        return value
    }

    public static func optionalBoundedInt(
        _ key: String,
        in arguments: [String: MCPJSONValue],
        default defaultValue: Int,
        range: ClosedRange<Int>
    ) throws -> Int {
        guard let raw = arguments[key], raw != .null else {
            return defaultValue
        }
        guard case .int(let int64Value) = raw,
              let intValue = Int(exactly: int64Value),
              range.contains(intValue) else {
            throw MCPArgumentValidationError(
                "Argument '\(key)' must be an integer between \(range.lowerBound) and \(range.upperBound)."
            )
        }
        return intValue
    }

    public static func optionalNilableBoundedInt(
        _ key: String,
        in arguments: [String: MCPJSONValue],
        range: ClosedRange<Int>
    ) throws -> Int? {
        guard let raw = arguments[key], raw != .null else {
            return nil
        }
        guard case .int(let int64Value) = raw,
              let intValue = Int(exactly: int64Value),
              range.contains(intValue) else {
            throw MCPArgumentValidationError(
                "Argument '\(key)' must be an integer between \(range.lowerBound) and \(range.upperBound)."
            )
        }
        return intValue
    }

    private static let allowedReviewMetadataKeys: Set<String> = [
        "title",
        "message",
        "agent",
        "session"
    ]

    private static let allowedReviewSessionKeys: Set<String> = [
        "provider",
        "id",
        "url"
    ]

    /// Validates an optional top-level tool argument `meta` object (`title`, `message`, `agent`,
    /// and nested `session` with `provider`, `id`, `url`). Enforces strict key allowlists, field
    /// types, NUL-byte rejection, and UTF-8 byte limits, then delegates normalization/sanitization
    /// to `ReviewSubmissionMetadata` and `ReviewSessionReference`. Never opens URLs or echoes values.
    public static func optionalReviewMetadata(
        _ key: String,
        in arguments: [String: MCPJSONValue],
        limits: MCPInputLimits = .default
    ) throws -> ReviewSubmissionMetadata? {
        guard let raw = arguments[key], raw != .null else {
            return nil
        }
        guard case .object(let metaObject) = raw else {
            throw MCPArgumentValidationError("Argument '\(key)' must be an object.")
        }

        let unknownMetaKeys = metaObject.keys.filter { !allowedReviewMetadataKeys.contains($0) }.sorted()
        if let firstUnknown = unknownMetaKeys.first {
            throw MCPArgumentValidationError("Unknown argument: '\(key).\(firstUnknown)'.")
        }

        let title = try optionalMetadataString(
            "title",
            qualifiedKey: "\(key).title",
            in: metaObject,
            maxBytes: limits.maxMetaTitleBytes
        )
        let message = try optionalMetadataString(
            "message",
            qualifiedKey: "\(key).message",
            in: metaObject,
            maxBytes: limits.maxMetaMessageBytes
        )
        let agent = try optionalMetadataString(
            "agent",
            qualifiedKey: "\(key).agent",
            in: metaObject,
            maxBytes: limits.maxMetaAgentBytes
        )

        let session: ReviewSessionReference?
        if let rawSession = metaObject["session"], rawSession != .null {
            guard case .object(let sessionObject) = rawSession else {
                throw MCPArgumentValidationError("Argument '\(key).session' must be an object.")
            }

            let unknownSessionKeys = sessionObject.keys.filter { !allowedReviewSessionKeys.contains($0) }.sorted()
            if let firstUnknown = unknownSessionKeys.first {
                throw MCPArgumentValidationError("Unknown argument: '\(key).session.\(firstUnknown)'.")
            }

            let provider = try optionalMetadataString(
                "provider",
                qualifiedKey: "\(key).session.provider",
                in: sessionObject,
                maxBytes: limits.maxMetaSessionProviderBytes
            )
            let id = try optionalMetadataString(
                "id",
                qualifiedKey: "\(key).session.id",
                in: sessionObject,
                maxBytes: limits.maxMetaSessionIDBytes
            )
            let url = try optionalMetadataString(
                "url",
                qualifiedKey: "\(key).session.url",
                in: sessionObject,
                maxBytes: limits.maxMetaSessionURLBytes
            )

            let candidate = ReviewSessionReference(provider: provider, id: id, url: url)
            session = candidate.isEmpty ? nil : candidate
        } else {
            session = nil
        }

        let metadata = ReviewSubmissionMetadata(
            title: title,
            message: message,
            agent: agent,
            session: session
        )
        return metadata.isEmpty ? nil : metadata
    }

    private static func optionalMetadataString(
        _ key: String,
        qualifiedKey: String,
        in object: [String: MCPJSONValue],
        maxBytes: Int
    ) throws -> String? {
        guard let raw = object[key], raw != .null else {
            return nil
        }
        guard case .string(let value) = raw else {
            throw MCPArgumentValidationError("Argument '\(qualifiedKey)' must be a string.")
        }
        if value.utf8.contains(0) {
            throw MCPArgumentValidationError("Argument '\(qualifiedKey)' must not contain NUL bytes.")
        }
        if value.utf8.count > maxBytes {
            throw MCPArgumentValidationError(
                "Argument '\(qualifiedKey)' exceeds maximum size of \(maxBytes) UTF-8 bytes.",
                code: .payloadTooLarge
            )
        }
        return value
    }

    private static func validateRelativePath(
        _ value: String,
        allowTrailingSlash: Bool,
        key: String
    ) throws {
        for scalar in value.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F {
            throw MCPArgumentValidationError(
                "Argument '\(key)' must not contain control characters.",
                code: .invalidPath
            )
        }
        if value.hasPrefix("/") || value.hasPrefix("~") || value.contains("\\") {
            throw MCPArgumentValidationError(
                "Argument '\(key)' must be a relative forward-slash path within the library.",
                code: .invalidPath
            )
        }
        if !allowTrailingSlash && value.hasSuffix("/") {
            throw MCPArgumentValidationError(
                "Argument '\(key)' must refer to a file, not a directory.",
                code: .invalidPath
            )
        }
        var trimmed = value
        if allowTrailingSlash {
            while trimmed.hasSuffix("/") {
                trimmed.removeLast()
            }
        }
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        for segment in segments {
            if segment.isEmpty || segment == "." || segment == ".." {
                throw MCPArgumentValidationError(
                    "Argument '\(key)' contains a disallowed path segment.",
                    code: .invalidPath
                )
            }
        }
    }
}
