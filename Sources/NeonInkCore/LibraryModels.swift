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

public struct DocumentItem: Hashable, Identifiable, Sendable {
    public let id: DocumentID
    public let title: String
    public let fileName: String
    public let relativePath: String
    public let directoryPath: String
    public let format: DocumentFormat
    public let fileSize: Int64
    public let modifiedAt: Date?

    public init(
        id: DocumentID,
        title: String,
        fileName: String,
        relativePath: String,
        directoryPath: String,
        format: DocumentFormat,
        fileSize: Int64,
        modifiedAt: Date?
    ) {
        self.id = id
        self.title = title
        self.fileName = fileName
        self.relativePath = relativePath
        self.directoryPath = directoryPath
        self.format = format
        self.fileSize = fileSize
        self.modifiedAt = modifiedAt
    }

    public var libraryID: UUID { id.libraryID }
}

public struct FolderNode: Identifiable, Hashable, Sendable {
    public let id: String
    public let libraryID: UUID
    public let name: String
    public let relativePath: String
    public let children: [FolderNode]
    public let documentCount: Int

    public init(
        libraryID: UUID,
        name: String,
        relativePath: String,
        children: [FolderNode],
        documentCount: Int
    ) {
        self.id = "\(libraryID.uuidString)::\(relativePath)"
        self.libraryID = libraryID
        self.name = name
        self.relativePath = relativePath
        self.children = children
        self.documentCount = documentCount
    }
}

public struct ReadingAnchor: Codable, Equatable, Hashable, Sendable {
    /// Absent on positions saved by the original reader. Live and Source
    /// share LF-normalized Markdown offsets, independent of reader layout.
    public enum CoordinateSpace: String, Codable, Sendable { case editor }
    public var coordinateSpace: CoordinateSpace?
    public var headingPath: [String]
    public var snippet: String
    public var characterOffset: Int
    public var scrollFraction: Double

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
    public var rootIdentity: LibraryRootIdentity?
    public var exclusions: [String]
    public var lastDocumentPath: String?
    public var readingPositions: [String: ReadingAnchor]

    public init(
        id: UUID = UUID(),
        displayName: String,
        rootPath: String,
        bookmarkData: Data? = nil,
        exclusions: [String] = LibraryRecord.defaultExclusions,
        lastDocumentPath: String? = nil,
        readingPositions: [String: ReadingAnchor] = [:],
        rootIdentity: LibraryRootIdentity? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.rootPath = rootPath
        self.bookmarkData = bookmarkData
        self.rootIdentity = rootIdentity
        self.exclusions = exclusions
        self.lastDocumentPath = lastDocumentPath
        self.readingPositions = readingPositions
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

public enum LibraryOverlap: Equatable, Sendable {
    case exactDuplicate(existing: LibraryRecord)
    case insideExisting(existing: LibraryRecord, relativeSubpath: String)
    case enclosesExisting(existing: LibraryRecord)

    public var existingLibrary: LibraryRecord {
        switch self {
        case .exactDuplicate(let existing),
             .insideExisting(let existing, _),
             .enclosesExisting(let existing):
            return existing
        }
    }

    public var explanation: String {
        switch self {
        case .exactDuplicate(let existing):
            return "This folder is already added as “\(existing.displayName)”."
        case .insideExisting(let existing, let subpath):
            return "This folder is already inside “\(existing.displayName)” (\(subpath)). Showing the existing subtree instead."
        case .enclosesExisting(let existing):
            return "This folder contains the existing library “\(existing.displayName)”. Showing the existing library instead of indexing it twice."
        }
    }
}

public enum SidebarSelection: Hashable, Codable, Sendable {
    case allLibraries
    case library(UUID)
    case folder(libraryID: UUID, relativePath: String)

    public var libraryID: UUID? {
        switch self {
        case .allLibraries: return nil
        case .library(let id): return id
        case .folder(let id, _): return id
        }
    }

    public var folderPath: String? {
        switch self {
        case .folder(_, let path): return path
        case .allLibraries, .library: return nil
        }
    }
}

public struct OutlineHeading: Identifiable, Hashable, Sendable {
    public let id: String
    public let index: Int
    public let level: Int
    public let title: String
    public let slug: String
    public let headingPath: [String]

    public init(
        index: Int,
        level: Int,
        title: String,
        slug: String,
        headingPath: [String]
    ) {
        self.id = "\(index)-\(slug)"
        self.index = index
        self.level = level
        self.title = title
        self.slug = slug
        self.headingPath = headingPath
    }

    public static func makeSlug(from text: String) -> String {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var result = ""
        var previousWasDash = false
        for scalar in lower.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                result.unicodeScalars.append(scalar)
                previousWasDash = false
            } else if scalar == " " || scalar == "-" || scalar == "_" {
                if !previousWasDash && !result.isEmpty {
                    result.append("-")
                    previousWasDash = true
                }
            }
        }
        while result.hasSuffix("-") {
            result.removeLast()
        }
        return result.isEmpty ? "section" : result
    }
}
