import Foundation

/// Errors raised while reading documents and their revisions.
/// Error descriptions never include host filesystem root paths or metadata of private libraries.
public enum DocumentReadError: Error, LocalizedError, Equatable, Sendable {
    case invalidPath(String)
    case excludedPath(path: String)
    case unsupportedFileType(path: String)
    case symlinkNotAllowed(path: String)
    case notRegularFile(path: String)
    case documentNotFound(path: String)
    case libraryUnavailable(libraryID: UUID)
    case unreadableDocument(path: String)
    case fileTooLarge(path: String, actualBytes: Int64, maxBytes: Int)
    case invalidUTF8(path: String)
    case invalidSectionID(String)
    case staleRevision(expectedRevision: String, actualRevision: String)
    case unsupportedOperation(String)

    /// Stable snake_case error code suitable for wire error responses.
    public var code: String {
        switch self {
        case .invalidPath:
            return "invalid_path"
        case .excludedPath:
            return "excluded_path"
        case .unsupportedFileType:
            return "unsupported_file_type"
        case .symlinkNotAllowed:
            return "symlink_not_allowed"
        case .notRegularFile:
            return "not_regular_file"
        case .documentNotFound:
            return "document_not_found"
        case .libraryUnavailable:
            return "library_unavailable"
        case .unreadableDocument:
            return "unreadable_document"
        case .fileTooLarge:
            return "file_too_large"
        case .invalidUTF8:
            return "invalid_utf8"
        case .invalidSectionID:
            return "invalid_section_id"
        case .staleRevision:
            return "stale_revision"
        case .unsupportedOperation:
            return "unsupported_operation"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidPath(let reason):
            return "Invalid relative path: \(reason)"
        case .excludedPath(let path):
            return "Path is excluded by library rules: \(path)"
        case .unsupportedFileType(let path):
            return "Unsupported document format (only Markdown and HTML are allowed): \(path)"
        case .symlinkNotAllowed(let path):
            return "Symbolic links are not allowed: \(path)"
        case .notRegularFile(let path):
            return "Target is not a regular file: \(path)"
        case .documentNotFound(let path):
            return "Document not found: \(path)"
        case .libraryUnavailable(let libraryID):
            return "Library is unavailable: \(libraryID.uuidString)"
        case .unreadableDocument(let path):
            return "Document could not be read: \(path)"
        case .fileTooLarge(let path, let actualBytes, let maxBytes):
            return "Document exceeds maximum read size (\(actualBytes) > \(maxBytes) bytes): \(path)"
        case .invalidUTF8(let path):
            if path.isEmpty {
                return "Document is not valid UTF-8 text."
            }
            return "Document is not valid UTF-8 text: \(path)"
        case .invalidSectionID(let reason):
            return "Invalid section identifier: \(reason)"
        case .staleRevision(let expectedRevision, let actualRevision):
            return "Revision mismatch: expected \(expectedRevision), current revision is \(actualRevision)."
        case .unsupportedOperation(let reason):
            return reason
        }
    }
}
