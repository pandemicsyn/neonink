import Foundation

public struct DocumentItem: Hashable, Identifiable, Sendable {
    public let id: DocumentID
    public let title: String
    public let fileName: String
    public let relativePath: String
    public let directoryPath: String
    public let format: DocumentFormat
    public let fileSize: Int64
    public let modifiedAt: Date?
    /// Listing hint only. Always recheck availability before opening a file.
    public let isCloudOnly: Bool

    public init(
        id: DocumentID,
        title: String,
        fileName: String,
        relativePath: String,
        directoryPath: String,
        format: DocumentFormat,
        fileSize: Int64,
        modifiedAt: Date?,
        isCloudOnly: Bool = false
    ) {
        self.id = id
        self.title = title
        self.fileName = fileName
        self.relativePath = relativePath
        self.directoryPath = directoryPath
        self.format = format
        self.fileSize = fileSize
        self.modifiedAt = modifiedAt
        self.isCloudOnly = isCloudOnly
    }

    var cloudListing: Self {
        Self(id: id, title: title, fileName: fileName, relativePath: relativePath, directoryPath: directoryPath,
             format: format, fileSize: fileSize, modifiedAt: modifiedAt, isCloudOnly: true)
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
        explanation(canOpenSubpath: true)
    }

    public func explanation(canOpenSubpath: Bool) -> String {
        switch self {
        case .exactDuplicate(let existing):
            return "This folder is already added as “\(existing.displayName)”."
        case .insideExisting(let existing, let subpath):
            if canOpenSubpath && !subpath.isEmpty {
                return "“\(subpath)” is already in “\(existing.displayName)”. We’ve opened it there."
            }
            return "This folder is already in “\(existing.displayName)”. We’ve opened “\(existing.displayName)”."
        case .enclosesExisting(let existing):
            return "This folder already contains “\(existing.displayName)”. We opened that library. To add another, choose a separate folder."
        }
    }

    public var reconnectExplanation: String {
        switch self {
        case .exactDuplicate(let existing):
            return "This folder is already added as “\(existing.displayName)”. Choose a separate folder to reconnect."
        case .insideExisting(let existing, let subpath):
            return "“\(subpath)” is already in “\(existing.displayName)”. Choose a separate folder to reconnect."
        case .enclosesExisting(let existing):
            return "This folder already contains “\(existing.displayName)”. Choose a separate folder to reconnect."
        }
    }
}

public enum SidebarSelection: Hashable, Codable, Sendable {
    case allLibraries
    case favorites
    case collection(UUID)
    case library(UUID)
    case folder(libraryID: UUID, relativePath: String)

    public var libraryID: UUID? {
        switch self {
        case .allLibraries, .favorites, .collection: return nil
        case .library(let id): return id
        case .folder(let id, _): return id
        }
    }

    public var folderPath: String? {
        switch self {
        case .folder(_, let path): return path
        case .allLibraries, .favorites, .collection, .library: return nil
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
