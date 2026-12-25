import Foundation

/// Only confirmed provider states are reported. An unreadable file is not necessarily in iCloud.
public enum MCPDocumentAvailability: String, Codable, Sendable {
    case local
    case cloudOnly = "cloud_only"
    case downloading
}

/// Summary metadata for a discovered document in an authorized library.
public struct MCPDocumentSummary: Codable, Equatable, Hashable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let title: String
    public let format: DocumentFormat
    public let byteCount: Int64
    public let modifiedAt: Date?
    public let revision: String?
    /// Nil when the caller requested an inventory without checking the file.
    public let availability: MCPDocumentAvailability?

    public init(
        libraryID: UUID,
        path: String,
        title: String,
        format: DocumentFormat,
        byteCount: Int64,
        modifiedAt: Date? = nil,
        revision: String? = nil,
        availability: MCPDocumentAvailability? = nil
    ) {
        self.libraryID = libraryID
        self.path = path
        self.title = title
        self.format = format
        self.byteCount = byteCount
        self.modifiedAt = modifiedAt
        self.revision = revision
        self.availability = availability
    }

    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case title
        case format
        case byteCount = "byte_count"
        case modifiedAt = "modified_at"
        case revision
        case availability
    }
}

/// Result of listing documents across pre-authorized libraries.
public struct MCPDocumentListResult: Codable, Equatable, Sendable {
    public let documents: [MCPDocumentSummary]
    public let totalCount: Int
    public let hasMore: Bool
    public let incomplete: Bool

    public init(
        documents: [MCPDocumentSummary],
        totalCount: Int,
        hasMore: Bool,
        incomplete: Bool = false
    ) {
        self.documents = documents
        self.totalCount = totalCount
        self.hasMore = hasMore
        self.incomplete = incomplete
    }

    private enum CodingKeys: String, CodingKey {
        case documents
        case totalCount = "total_count"
        case hasMore = "has_more"
        case incomplete
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        documents = try container.decode([MCPDocumentSummary].self, forKey: .documents)
        totalCount = try container.decode(Int.self, forKey: .totalCount)
        hasMore = try container.decode(Bool.self, forKey: .hasMore)
        incomplete = try container.decodeIfPresent(Bool.self, forKey: .incomplete) ?? false
    }
}

/// Result of reading a UTF-8 Markdown or HTML document with its current SHA-256 revision.
public struct MCPDocumentReadResult: Codable, Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let revision: String
    public let format: DocumentFormat
    public let byteCount: Int
    public let content: String

    public init(
        libraryID: UUID,
        path: String,
        revision: String,
        format: DocumentFormat,
        byteCount: Int,
        content: String
    ) {
        self.libraryID = libraryID
        self.path = path
        self.revision = revision
        self.format = format
        self.byteCount = byteCount
        self.content = content
    }

    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case revision
        case format
        case byteCount = "byte_count"
        case content
    }
}

/// A single Markdown outline section with an opaque, revision-bound identifier and UTF-8 byte bounds.
public struct MCPOutlineSection: Codable, Equatable, Hashable, Sendable {
    public let sectionID: String
    public let index: Int
    public let level: Int
    public let title: String
    public let slug: String
    public let headingPath: [String]
    /// 0-based index among headings sharing the same normalized `headingPath`, disambiguating duplicates.
    public let occurrenceIndex: Int
    public let parentSectionID: String?
    /// 1-based starting line number of the heading.
    public let line: Int
    /// 1-based last line number included in this section.
    public let endLine: Int
    /// Inclusive UTF-8 byte offset where this section begins (including its heading).
    public let byteStart: Int
    /// Exclusive UTF-8 byte offset where this section ends (before the next same/higher heading or EOF).
    public let byteEnd: Int
    /// Short preview of the first meaningful body line immediately following this heading.
    public let preview: String

    public var byteRange: Range<Int> {
        byteStart..<byteEnd
    }

    public init(
        sectionID: String,
        index: Int,
        level: Int,
        title: String,
        slug: String,
        headingPath: [String],
        occurrenceIndex: Int,
        parentSectionID: String?,
        line: Int,
        endLine: Int,
        byteStart: Int,
        byteEnd: Int,
        preview: String
    ) {
        self.sectionID = sectionID
        self.index = index
        self.level = level
        self.title = title
        self.slug = slug
        self.headingPath = headingPath
        self.occurrenceIndex = occurrenceIndex
        self.parentSectionID = parentSectionID
        self.line = line
        self.endLine = endLine
        self.byteStart = byteStart
        self.byteEnd = byteEnd
        self.preview = preview
    }

    private enum CodingKeys: String, CodingKey {
        case sectionID = "section_id"
        case index
        case level
        case title
        case slug
        case headingPath = "heading_path"
        case occurrenceIndex = "occurrence_index"
        case parentSectionID = "parent_section_id"
        case line
        case endLine = "end_line"
        case byteStart = "byte_start"
        case byteEnd = "byte_end"
        case preview
    }
}

/// Revision-bound outline of a document.
public struct MCPOutlineResult: Codable, Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let revision: String
    public let format: DocumentFormat
    public let title: String
    public let sections: [MCPOutlineSection]

    public init(
        libraryID: UUID,
        path: String,
        revision: String,
        format: DocumentFormat,
        title: String,
        sections: [MCPOutlineSection]
    ) {
        self.libraryID = libraryID
        self.path = path
        self.revision = revision
        self.format = format
        self.title = title
        self.sections = sections
    }

    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case revision
        case format
        case title
        case sections
    }
}

/// Revision-bound read of a single Markdown section, including its heading and nested content.
public struct MCPSectionReadResult: Codable, Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let revision: String
    public let section: MCPOutlineSection
    public let content: String

    public init(
        libraryID: UUID,
        path: String,
        revision: String,
        section: MCPOutlineSection,
        content: String
    ) {
        self.libraryID = libraryID
        self.path = path
        self.revision = revision
        self.section = section
        self.content = content
    }

    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case revision
        case section
        case content
    }
}

/// A single live search hit inside an authorized library.
public struct MCPSearchHit: Codable, Equatable, Hashable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let revision: String
    public let format: DocumentFormat
    public let title: String
    public let matchedHeading: String?
    public let sectionID: String?
    public let line: Int?
    public let snippet: String
    public let score: Int

    public init(
        libraryID: UUID,
        path: String,
        revision: String,
        format: DocumentFormat,
        title: String,
        matchedHeading: String? = nil,
        sectionID: String? = nil,
        line: Int? = nil,
        snippet: String,
        score: Int
    ) {
        self.libraryID = libraryID
        self.path = path
        self.revision = revision
        self.format = format
        self.title = title
        self.matchedHeading = matchedHeading
        self.sectionID = sectionID
        self.line = line
        self.snippet = snippet
        self.score = score
    }

    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case revision
        case format
        case title
        case matchedHeading = "matched_heading"
        case sectionID = "section_id"
        case line
        case snippet
        case score
    }
}

/// Result of a live search across pre-authorized libraries.
public struct MCPSearchResult: Codable, Equatable, Sendable {
    public let query: String
    public let hits: [MCPSearchHit]
    public let totalMatches: Int
    public let truncated: Bool
    public let incomplete: Bool

    public init(
        query: String,
        hits: [MCPSearchHit],
        totalMatches: Int,
        truncated: Bool,
        incomplete: Bool = false
    ) {
        self.query = query
        self.hits = hits
        self.totalMatches = totalMatches
        self.truncated = truncated
        self.incomplete = incomplete
    }

    private enum CodingKeys: String, CodingKey {
        case query
        case hits
        case totalMatches = "total_matches"
        case truncated
        case incomplete
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(query: container.decode(String.self, forKey: .query),
                      hits: container.decode([MCPSearchHit].self, forKey: .hits),
                      totalMatches: container.decode(Int.self, forKey: .totalMatches),
                      truncated: container.decode(Bool.self, forKey: .truncated),
                      incomplete: container.decodeIfPresent(Bool.self, forKey: .incomplete) ?? false)
    }
}

/// A single link occurrence within a referring document pointing to the target document.
public struct MCPBacklinkReference: Codable, Equatable, Hashable, Sendable {
    public let rawHref: String
    public let fragment: String?
    public let line: Int
    public let context: String

    public init(
        rawHref: String,
        fragment: String?,
        line: Int,
        context: String
    ) {
        self.rawHref = rawHref
        self.fragment = fragment
        self.line = line
        self.context = context
    }

    private enum CodingKeys: String, CodingKey {
        case rawHref = "raw_href"
        case fragment
        case line
        case context
    }
}

/// A referring document in the same library that links to the target document.
public struct MCPBacklinkEntry: Codable, Equatable, Hashable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let revision: String
    public let format: DocumentFormat
    public let title: String
    public let references: [MCPBacklinkReference]
    public let referencesTruncated: Bool

    public init(
        libraryID: UUID,
        path: String,
        revision: String,
        format: DocumentFormat,
        title: String,
        references: [MCPBacklinkReference],
        referencesTruncated: Bool = false
    ) {
        self.libraryID = libraryID
        self.path = path
        self.revision = revision
        self.format = format
        self.title = title
        self.references = references
        self.referencesTruncated = referencesTruncated
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.libraryID = try container.decode(UUID.self, forKey: .libraryID)
        self.path = try container.decode(String.self, forKey: .path)
        self.revision = try container.decode(String.self, forKey: .revision)
        self.format = try container.decode(DocumentFormat.self, forKey: .format)
        self.title = try container.decode(String.self, forKey: .title)
        self.references = try container.decode([MCPBacklinkReference].self, forKey: .references)
        self.referencesTruncated = try container.decodeIfPresent(Bool.self, forKey: .referencesTruncated) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case revision
        case format
        case title
        case references
        case referencesTruncated = "references_truncated"
    }
}

/// Result of querying live backlinks for a target document inside an authorized library.
public struct MCPBacklinksResult: Codable, Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let revision: String
    public let backlinks: [MCPBacklinkEntry]
    public let totalCount: Int
    public let truncated: Bool
    public let incomplete: Bool

    public init(
        libraryID: UUID,
        path: String,
        revision: String,
        backlinks: [MCPBacklinkEntry],
        totalCount: Int,
        truncated: Bool,
        incomplete: Bool = false
    ) {
        self.libraryID = libraryID
        self.path = path
        self.revision = revision
        self.backlinks = backlinks
        self.totalCount = totalCount
        self.truncated = truncated
        self.incomplete = incomplete
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.libraryID = try container.decode(UUID.self, forKey: .libraryID)
        self.path = try container.decode(String.self, forKey: .path)
        self.revision = try container.decode(String.self, forKey: .revision)
        self.backlinks = try container.decode([MCPBacklinkEntry].self, forKey: .backlinks)
        self.totalCount = try container.decode(Int.self, forKey: .totalCount)
        self.truncated = try container.decode(Bool.self, forKey: .truncated)
        self.incomplete = try container.decodeIfPresent(Bool.self, forKey: .incomplete) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case revision
        case backlinks
        case totalCount = "total_count"
        case truncated
        case incomplete
    }
}
