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
public struct DocumentSource: Sendable {
    public let id: DocumentID
    public let fileURL: URL
    public let fileSizeBytes: Int64
    public let contentRevision: String
    public let sourceText: String
    public let isTruncatedExcerpt: Bool
    package let containsImageMarker: Bool
    public let fallbackReason: DocumentFallbackReason?

    public static let defaultMaxRenderBytes: Int = 2 * 1024 * 1024 // 2 MiB
    public static let fallbackExcerptBytes: Int = 64 * 1024 // 64 KiB

    /// The caller must authorize the root and perform this synchronous read off the UI thread.
    public static func load(documentID: DocumentID, in library: LibraryRecord) throws -> DocumentSource {
        try load(documentID: documentID, in: library, maxRenderBytes: defaultMaxRenderBytes)
    }

    package static func load(
        documentID: DocumentID,
        in library: LibraryRecord,
        maxRenderBytes: Int
    ) throws -> DocumentSource {
        guard let fileURL = LibraryFileSystem.resolveDocumentURL(for: documentID, in: library) else {
            throw CocoaError(.fileReadNoSuchFile)
        }

        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        return try load(documentID: documentID, fileURL: fileURL, handle: handle, maxRenderBytes: maxRenderBytes)
    }

    /// Text from an open editor, which can be ahead of the file.
    package static func buffer(_ text: String, documentID: DocumentID, fileURL: URL) -> DocumentSource {
        DocumentSource(
            id: documentID, fileURL: fileURL, fileSizeBytes: Int64(text.utf8.count), contentRevision: "", sourceText: text,
            isTruncatedExcerpt: false, containsImageMarker: text.contains("!["), fallbackReason: nil
        )
    }

    package static func load(documentID: DocumentID, fileURL: URL, handle: FileHandle, maxRenderBytes: Int) throws -> DocumentSource {
        let fileSize = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        return try read(documentID: documentID, fileURL: fileURL, handle: handle, initialSize: fileSize, maxRenderBytes: maxRenderBytes)
    }

    package static func read(documentID: DocumentID, fileURL: URL, handle: FileHandle, initialSize: UInt64, maxRenderBytes: Int) throws -> DocumentSource {
        let maxRenderBytes = max(0, maxRenderBytes)
        // Limit each allocation even when a caller sets an effectively unlimited budget.
        let oversized = initialSize > UInt64(maxRenderBytes)
        let readLimit = oversized ? fallbackExcerptBytes : min(maxRenderBytes, Int.max - 1) + 1
        let chunkSize = defaultMaxRenderBytes + 1
        var data = try handle.read(upToCount: min(readLimit, chunkSize)) ?? Data()
        while data.count < readLimit, UInt64(data.count) < initialSize || data.count >= chunkSize {
            guard let chunk = try handle.read(upToCount: min(readLimit - data.count, chunkSize)), !chunk.isEmpty else { break }
            data.append(chunk)
        }
        let size = Int64(data.count)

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
            let digest = try sha256Hex(initialChunk: data, continuingFrom: handle)
            if digest.bytes > maxRenderBytes {
                return excerpt(
                    .fileTooLarge(actualBytes: digest.bytes, limitBytes: maxRenderBytes),
                    revision: digest.revision,
                    bytes: digest.bytes
                )
            }
            // The file shrank after the size probe. If some bytes were only hashed,
            // read the same descriptor once in render mode, still bounded against growth.
            if digest.bytes > size {
                try handle.seek(toOffset: 0)
                return try read(documentID: documentID, fileURL: fileURL, handle: handle,
                                initialSize: UInt64(digest.bytes), maxRenderBytes: maxRenderBytes)
            }
        }

        let revision = DocumentRevisionHasher.sha256Hex(data: data)
        guard let text = String(data: data, encoding: .utf8) else {
            return excerpt(.invalidUTF8, revision: revision, bytes: size)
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
    ) throws -> (revision: String, bytes: Int64) {
        var bytes = Int64(initialChunk.count)
        var hasher = SHA256()
        if !initialChunk.isEmpty {
            hasher.update(data: initialChunk)
        }
        while true {
            let finished: Bool = try autoreleasepool {
                guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                    return true
                }
                bytes += Int64(chunk.count)
                hasher.update(data: chunk)
                return false
            }
            if finished {
                break
            }
        }
        return (DocumentRevisionHasher.hexString(for: hasher.finalize()), bytes)
    }
}
