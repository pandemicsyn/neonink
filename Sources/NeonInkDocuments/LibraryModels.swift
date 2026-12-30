import Foundation

public enum DocumentFormat: String, Codable, Sendable, Equatable, Hashable {
    case markdown
    case html

    public static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd"]
    public static let htmlExtensions: Set<String> = ["html", "htm"]

    public static func from(fileExtension ext: String) -> DocumentFormat? {
        let lower = ext.lowercased()
        if markdownExtensions.contains(lower) {
            return .markdown
        }
        if htmlExtensions.contains(lower) {
            return .html
        }
        return nil
    }

    public var badgeLabel: String {
        switch self {
        case .markdown: return "MD"
        case .html: return "HTML"
        }
    }
}

public struct DocumentID: Hashable, Codable, Identifiable, Sendable {
    public let libraryID: UUID
    public let relativePath: String

    public var id: Self { self }

    public init(libraryID: UUID, relativePath: String) {
        self.libraryID = libraryID
        self.relativePath = relativePath
    }

    public var fileName: String {
        (relativePath as NSString).lastPathComponent
    }

    public var directoryPath: String {
        let dir = (relativePath as NSString).deletingLastPathComponent
        return dir == "." ? "" : dir
    }

    public var format: DocumentFormat {
        DocumentFormat.from(fileExtension: (relativePath as NSString).pathExtension) ?? .markdown
    }
}

public struct ReadingAnchor: Codable, Equatable, Hashable, Sendable {
    /// Absent on positions saved by the original reader. Live and Source
    /// share LF-normalized Markdown offsets, independent of reader layout.
    public enum CoordinateSpace: String, Codable, Sendable { case editor }
    /// The vertical position of the sampled line is meaningful only in the
    /// same rendered text. Older anchors still resolve by snippet and heading.
    package struct Viewport: Codable, Equatable, Hashable, Sendable {
        package let revision: String
        package let length: Int
        package let lineY: Double

        package init(revision: String, length: Int, lineY: Double) {
            self.revision = revision
            self.length = length
            self.lineY = lineY
        }
    }

    package var viewport: Viewport?
    public var coordinateSpace: CoordinateSpace?
    public var headingPath: [String]
    public var snippet: String
    public var characterOffset: Int
    public var scrollFraction: Double

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            headingPath: values.decode([String].self, forKey: .headingPath),
            snippet: values.decode(String.self, forKey: .snippet),
            characterOffset: values.decode(Int.self, forKey: .characterOffset),
            scrollFraction: values.decode(Double.self, forKey: .scrollFraction)
        )
        viewport = try values.decodeIfPresent(Viewport.self, forKey: .viewport)
        coordinateSpace = try values.decodeIfPresent(CoordinateSpace.self, forKey: .coordinateSpace)
    }

    package func projectedOffset(utf16Length: Int) -> Int {
        guard utf16Length > 1, scrollFraction > 0 else { return 0 }
        let last = utf16Length - 1
        guard scrollFraction < 1 else { return last }
        return Int(exactly: (Double(last) * scrollFraction).rounded()) ?? last
    }

    public init(
        headingPath: [String] = [],
        snippet: String = "",
        characterOffset: Int = 0,
        scrollFraction: Double = 0
    ) {
        self.headingPath = headingPath
        self.snippet = snippet
        self.characterOffset = max(0, characterOffset)
        self.scrollFraction = min(max(0, scrollFraction), 1)
    }
}

public struct LibraryRecord: Codable, Identifiable, Equatable, Hashable, Sendable {
    public enum PendingReviewReset: String, Codable, Sendable {
        case queueAndInbox
        case inboxOnly
    }

    public static let defaultExclusions: [String] = [
        ".git", ".hg", ".svn",
        "node_modules", "vendor",
        "build", "dist", "DerivedData", "target", "Pods",
        ".build", ".swiftpm"
    ]

    public let id: UUID
    public var displayName: String
    public var rootPath: String
    public var bookmarkData: Data?
    /// Saved atomically with a replacement identity. Older registrations have no pending reset.
    public var pendingReviewReset: PendingReviewReset?
    /// A replacement can reuse every old document ID. Keep collections off the
    /// prior index across launches until this particular replacement commits.
    package var pendingCollectionIndex: UUID?
    public var rootIdentity: LibraryRootIdentity?
    /// An app-managed example. A personal folder with the same name stays personal.
    package var sampleVersion: Int?
    package var isSample: Bool { sampleVersion != nil }
    public var exclusions: [String]
    public var lastDocumentPath: String?
    // Optional for workspaces saved before folding.
    public var documentFolds: DocumentFolds?

    public init(
        id: UUID = UUID(),
        displayName: String,
        rootPath: String,
        bookmarkData: Data? = nil,
        exclusions: [String] = LibraryRecord.defaultExclusions,
        lastDocumentPath: String? = nil,
        rootIdentity: LibraryRootIdentity? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.rootPath = rootPath
        self.bookmarkData = bookmarkData
        self.rootIdentity = rootIdentity
        self.exclusions = exclusions
        self.lastDocumentPath = lastDocumentPath
    }

    public var rootURL: URL {
        URL(fileURLWithPath: rootPath, isDirectory: true).standardizedFileURL
    }

    public var lastDocumentID: DocumentID? {
        guard let lastDocumentPath, !lastDocumentPath.isEmpty else { return nil }
        return DocumentID(libraryID: id, relativePath: lastDocumentPath)
    }
}

public struct FilesystemIdentity: Equatable, Hashable, Sendable {
    public let systemNumber: UInt64
    public let fileNumber: UInt64

    public init(systemNumber: UInt64, fileNumber: UInt64) {
        self.systemNumber = systemNumber
        self.fileNumber = fileNumber
    }
}
