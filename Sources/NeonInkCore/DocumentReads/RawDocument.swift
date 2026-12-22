import Foundation

/// Raw document bytes and metadata captured from a single pinned file descriptor read.
public struct RawDocument: Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let revision: String
    public let format: DocumentFormat
    public let data: Data
    public let modifiedAt: Date?

    public var byteCount: Int { data.count }

    public init(
        libraryID: UUID,
        path: String,
        revision: String,
        format: DocumentFormat,
        data: Data,
        modifiedAt: Date? = nil
    ) {
        self.libraryID = libraryID
        self.path = path
        self.revision = revision
        self.format = format
        self.data = data
        self.modifiedAt = modifiedAt
    }
}
