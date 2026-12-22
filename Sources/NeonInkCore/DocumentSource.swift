import CryptoKit
import Foundation

public enum DocumentFallbackReason: Equatable, Sendable {
    case fileTooLarge(actualBytes: Int64, limitBytes: Int)
    case invalidUTF8
    case parserRejected(actualBytes: Int, limitBytes: Int)
    case emptyDocument
    case readError(String)
}

/// A bounded source read. The revision covers the entire file, even for lossy excerpts.
struct DocumentSource: Sendable {
    let id: DocumentID
    let fileURL: URL
    let fileSizeBytes: Int64
    let contentRevision: String
    let sourceText: String
    let isTruncatedExcerpt: Bool
    let containsImageMarker: Bool
    let fallbackReason: DocumentFallbackReason?

    static let defaultMaxRenderBytes: Int = 2 * 1024 * 1024 // 2 MiB
    static let fallbackExcerptBytes: Int = 64 * 1024 // 64 KiB

    static func load(
        documentID: DocumentID,
        in library: LibraryRecord,
        maxRenderBytes: Int = defaultMaxRenderBytes
    ) throws -> DocumentSource {
        guard let fileURL = LibraryFileSystem.resolveDocumentURL(
            relativePath: documentID.relativePath,
            in: library.rootURL
        ) else {
            throw CocoaError(.fileReadNoSuchFile)
        }

        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        let fileSize = try handle.seekToEnd()
        try handle.seek(toOffset: 0)

        // Check the size before allocating, then defend against concurrent growth.
        let oversized = fileSize > UInt64(maxRenderBytes)
        let data = try handle.read(upToCount: oversized ? fallbackExcerptBytes : maxRenderBytes + 1) ?? Data()
        let size = oversized ? Int64(fileSize) : Int64(data.count)

        func excerpt(_ reason: DocumentFallbackReason, revision: String, bytes: Int64) -> DocumentSource {
            DocumentSource(
                id: documentID,
                fileURL: fileURL,
                fileSizeBytes: bytes,
                contentRevision: revision,
                sourceText: String(decoding: data.prefix(fallbackExcerptBytes), as: UTF8.self),
                isTruncatedExcerpt: reason != .invalidUTF8 || data.count > fallbackExcerptBytes,
                containsImageMarker: false,
                fallbackReason: reason
            )
        }

        if oversized || data.count > maxRenderBytes {
            return try excerpt(
                .fileTooLarge(actualBytes: size, limitBytes: maxRenderBytes),
                revision: sha256Hex(initialChunk: data, continuingFrom: handle),
                bytes: size
            )
        }

        let revision = DocumentRevisionHasher.sha256Hex(data: data)
        guard let text = String(data: data, encoding: .utf8) else {
            return excerpt(.invalidUTF8, revision: revision, bytes: size)
        }
        let count = text.utf8.count
        if count > maxRenderBytes {
            return excerpt(
                .parserRejected(actualBytes: count, limitBytes: maxRenderBytes),
                revision: revision,
                bytes: Int64(count)
            )
        }
        return DocumentSource(
            id: documentID,
            fileURL: fileURL,
            fileSizeBytes: size,
            contentRevision: revision,
            sourceText: text,
            isTruncatedExcerpt: false,
            containsImageMarker: documentID.format == .markdown && data.range(of: Data("![".utf8)) != nil,
            fallbackReason: nil
        )
    }

    private static func sha256Hex(
        initialChunk: Data,
        continuingFrom handle: FileHandle,
        chunkSize: Int = DocumentRevisionHasher.defaultChunkSize
    ) throws -> String {
        var hasher = SHA256()
        if !initialChunk.isEmpty {
            hasher.update(data: initialChunk)
        }
        while true {
            let finished: Bool = try autoreleasepool {
                guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                    return true
                }
                hasher.update(data: chunk)
                return false
            }
            if finished {
                break
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
