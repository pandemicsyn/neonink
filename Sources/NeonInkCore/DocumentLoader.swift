import CryptoKit
import Foundation
import MarkdownKit

public enum DocumentFallbackReason: Equatable, Sendable {
    case fileTooLarge(actualBytes: Int64, limitBytes: Int)
    case invalidUTF8
    case parserRejected(actualBytes: Int, limitBytes: Int)
    case emptyDocument
    case readError(String)

    public var title: String {
        bannerMessage(for: .markdown)
    }

    public func bannerMessage(for format: DocumentFormat) -> String {
        switch (format, self) {
        case (.html, .fileTooLarge(let actual, let limit)):
            let actualMB = String(format: "%.2f MiB", Double(actual) / (1024 * 1024))
            let limitMB = String(format: "%.0f MiB", Double(limit) / (1024 * 1024))
            return "HTML file exceeds the \(limitMB) isolated preview limit (\(actualMB)). Showing a bounded 64 KiB source preview."
        case (.html, .invalidUTF8):
            return "HTML file is not valid UTF-8 text. Showing a bounded source preview."
        case (.html, .parserRejected(let actual, let limit)):
            return "HTML file exceeded the \(limit) byte preview limit (\(actual) bytes). Showing a bounded source preview."
        case (.html, .emptyDocument):
            return "HTML file has no previewable content. Showing source."
        case (.html, .readError(let detail)):
            return "Could not prepare isolated HTML preview: \(detail) Showing source."
        case (.markdown, .fileTooLarge(let actual, let limit)):
            let actualMB = String(format: "%.2f MiB", Double(actual) / (1024 * 1024))
            let limitMB = String(format: "%.0f MiB", Double(limit) / (1024 * 1024))
            return "File exceeds the \(limitMB) rich rendering limit (\(actualMB)). Showing a bounded 64 KiB source preview."
        case (.markdown, .invalidUTF8):
            return "File is not valid UTF-8 text. Showing a bounded source preview."
        case (.markdown, .parserRejected(let actual, let limit)):
            return "Markdown parser rejected input (\(actual) bytes > \(limit) bytes). Showing source."
        case (.markdown, .emptyDocument):
            return "No renderable Markdown blocks found. Showing source."
        case (.markdown, .readError(let detail)):
            return "Could not load document: \(detail)"
        }
    }
}

public enum ReaderPresentationMode: Equatable, Sendable {
    case empty
    case richMarkdown
    case isolatedHTML
    case source(isForcedFallback: Bool)

    public var isSourceMode: Bool {
        if case .source = self {
            return true
        }
        return false
    }

    public var isIsolatedHTML: Bool {
        self == .isolatedHTML
    }
}

/// Authoritative presentation and source-toggle gating for loaded documents.
/// Ensures any document with a `DocumentFallbackReason` (including oversized or invalid-UTF-8 HTML)
/// stays locked in bounded source view and cannot be toggled into full WebKit or rich rendering.
public struct DocumentPresentationState: Equatable, Sendable {
    public private(set) var showSourceView: Bool

    public init(showSourceView: Bool = false) {
        self.showSourceView = showSourceView
    }

    public mutating func reset() {
        showSourceView = false
    }

    public mutating func applyLoadedDocument(_ document: LoadedDocument) {
        if document.forcesSourceFallback {
            showSourceView = true
        }
    }

    public func presentationMode(for document: LoadedDocument?) -> ReaderPresentationMode {
        guard let document else { return .empty }
        if document.forcesSourceFallback {
            return .source(isForcedFallback: true)
        }
        if showSourceView {
            return .source(isForcedFallback: false)
        }
        if document.canRenderIsolatedHTML {
            return .isolatedHTML
        }
        if document.canRenderRichMarkdown {
            return .richMarkdown
        }
        return .source(isForcedFallback: true)
    }

    public func canToggleSourceView(for document: LoadedDocument?) -> Bool {
        guard let document else { return false }
        return document.canRenderDocument
    }

    @discardableResult
    public mutating func toggleSourceView(for document: LoadedDocument?) -> Bool {
        guard let document else { return false }
        guard document.canRenderDocument else {
            showSourceView = true
            return false
        }
        showSourceView.toggle()
        return true
    }

    @discardableResult
    public mutating func setShowSourceView(_ requested: Bool, for document: LoadedDocument?) -> Bool {
        guard let document else {
            if !requested {
                showSourceView = false
            }
            return false
        }
        if !requested && document.forcesSourceFallback {
            showSourceView = true
            return false
        }
        showSourceView = requested
        return true
    }
}

public struct LoadedDocument: Sendable {
    public let id: DocumentID
    public let fileURL: URL
    public let format: DocumentFormat
    public let fileSizeBytes: Int64
    /// SHA-256 hex digest bound directly to the exact file bytes read from the open file descriptor.
    public let contentRevision: String
    public let sourceText: String
    public let isTruncatedExcerpt: Bool
    public let parsedDocument: DocumentNode?
    public let outline: [OutlineHeading]
    public let fallbackReason: DocumentFallbackReason?
    public let parseDiagnostics: [String]

    public var canRenderRichMarkdown: Bool {
        format == .markdown && parsedDocument != nil && fallbackReason == nil
    }

    public var canRenderIsolatedHTML: Bool {
        format == .html && fallbackReason == nil
    }

    public var canRenderDocument: Bool {
        canRenderRichMarkdown || canRenderIsolatedHTML
    }

    public var forcesSourceFallback: Bool {
        fallbackReason != nil || !canRenderDocument
    }

    public init(
        id: DocumentID,
        fileURL: URL,
        format: DocumentFormat,
        fileSizeBytes: Int64,
        contentRevision: String? = nil,
        sourceText: String,
        isTruncatedExcerpt: Bool,
        parsedDocument: DocumentNode?,
        outline: [OutlineHeading],
        fallbackReason: DocumentFallbackReason?,
        parseDiagnostics: [String]
    ) {
        self.id = id
        self.fileURL = fileURL
        self.format = format
        self.fileSizeBytes = fileSizeBytes
        self.contentRevision = contentRevision ?? DocumentRevisionHasher.sha256Hex(data: Data(sourceText.utf8))
        self.sourceText = sourceText
        self.isTruncatedExcerpt = isTruncatedExcerpt
        self.parsedDocument = parsedDocument
        self.outline = outline
        self.fallbackReason = fallbackReason
        self.parseDiagnostics = parseDiagnostics
    }
}

/// AST plugin that resolves relative local image paths strictly within the containing library root
/// so MarkdownKit's ImageAttachmentBuilder can load local images without escaping the library.
public struct LibraryImageRewritingPlugin: ASTPlugin {
    public let documentURL: URL
    public let libraryRootURL: URL

    public init(documentURL: URL, libraryRootURL: URL) {
        self.documentURL = documentURL
        self.libraryRootURL = libraryRootURL
    }

    public func visit(_ nodes: [MarkdownNode]) -> [MarkdownNode] {
        AST.transform(nodes) { node in
            guard let image = node as? ImageNode, let rawSource = image.source else {
                return .unchanged
            }
            if let resolved = LibraryFileSystem.resolveLocalAssetURL(
                source: rawSource,
                relativeTo: documentURL,
                in: libraryRootURL
            ) {
                return .skipChildren(
                    ImageNode(
                        range: image.range,
                        source: resolved.absoluteString,
                        altText: image.altText,
                        title: image.title
                    )
                )
            }
            // Neutralize any remote or out-of-library image source so local-only policy falls back cleanly to alt text
            return .skipChildren(
                ImageNode(
                    range: image.range,
                    source: nil,
                    altText: image.altText ?? rawSource,
                    title: image.title
                )
            )
        }
    }
}

public enum DocumentLoader {
    public static let defaultMaxRenderBytes: Int = 2 * 1024 * 1024 // 2 MiB
    public static let fallbackExcerptBytes: Int = 64 * 1024 // 64 KiB

    public static func load(
        documentID: DocumentID,
        in library: LibraryRecord,
        maxRenderBytes: Int = defaultMaxRenderBytes
    ) throws -> LoadedDocument {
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

        let format = documentID.format

        // 1. Check file size BEFORE allocating a full buffer
        if fileSize > UInt64(maxRenderBytes) {
            let excerptData = try handle.read(upToCount: fallbackExcerptBytes) ?? Data()
            let contentRevision = try sha256Hex(initialChunk: excerptData, continuingFrom: handle)
            let excerptText = String(decoding: excerptData, as: UTF8.self)
            return LoadedDocument(
                id: documentID,
                fileURL: fileURL,
                format: format,
                fileSizeBytes: Int64(fileSize),
                contentRevision: contentRevision,
                sourceText: excerptText,
                isTruncatedExcerpt: true,
                parsedDocument: nil,
                outline: [],
                fallbackReason: .fileTooLarge(actualBytes: Int64(fileSize), limitBytes: maxRenderBytes),
                parseDiagnostics: []
            )
        }

        // Read bounded up to maxRenderBytes + 1 to defend against concurrent file growth
        let data = try handle.read(upToCount: maxRenderBytes + 1) ?? Data()
        if data.count > maxRenderBytes {
            let contentRevision = try sha256Hex(initialChunk: data, continuingFrom: handle)
            let excerptText = String(decoding: data.prefix(fallbackExcerptBytes), as: UTF8.self)
            return LoadedDocument(
                id: documentID,
                fileURL: fileURL,
                format: format,
                fileSizeBytes: Int64(data.count),
                contentRevision: contentRevision,
                sourceText: excerptText,
                isTruncatedExcerpt: true,
                parsedDocument: nil,
                outline: [],
                fallbackReason: .fileTooLarge(actualBytes: Int64(data.count), limitBytes: maxRenderBytes),
                parseDiagnostics: []
            )
        }

        let contentRevision = DocumentRevisionHasher.sha256Hex(data: data)

        // 2. Decode UTF-8 and check decoded byte count before passing to MarkdownKit
        guard let decodedText = String(data: data, encoding: .utf8) else {
            let excerptText = String(decoding: data.prefix(fallbackExcerptBytes), as: UTF8.self)
            return LoadedDocument(
                id: documentID,
                fileURL: fileURL,
                format: format,
                fileSizeBytes: Int64(data.count),
                contentRevision: contentRevision,
                sourceText: excerptText,
                isTruncatedExcerpt: data.count > fallbackExcerptBytes,
                parsedDocument: nil,
                outline: [],
                fallbackReason: .invalidUTF8,
                parseDiagnostics: []
            )
        }

        let decodedUTF8Count = decodedText.utf8.count
        if decodedUTF8Count > maxRenderBytes {
            let excerptText = String(decoding: data.prefix(fallbackExcerptBytes), as: UTF8.self)
            return LoadedDocument(
                id: documentID,
                fileURL: fileURL,
                format: format,
                fileSizeBytes: Int64(decodedUTF8Count),
                contentRevision: contentRevision,
                sourceText: excerptText,
                isTruncatedExcerpt: true,
                parsedDocument: nil,
                outline: [],
                fallbackReason: .parserRejected(actualBytes: decodedUTF8Count, limitBytes: maxRenderBytes),
                parseDiagnostics: []
            )
        }

        // 3. Standalone HTML reports don't go through MarkdownParser
        if format == .html {
            return LoadedDocument(
                id: documentID,
                fileURL: fileURL,
                format: .html,
                fileSizeBytes: Int64(data.count),
                contentRevision: contentRevision,
                sourceText: decodedText,
                isTruncatedExcerpt: false,
                parsedDocument: nil,
                outline: [],
                fallbackReason: nil,
                parseDiagnostics: []
            )
        }

        // 4. Parse Markdown with explicit 2 MiB budget and safe local image rewriting
        var parser = MarkdownParser(
            limits: MarkdownParser.ResourceLimits(maximumInputBytes: maxRenderBytes)
        )
        // Both inline and reference Markdown images start with ![. No other
        // plugin runs before this one. Skip a full AST rewrite pass when that
        // marker is absent, especially on large prose-only notes.
        if data.range(of: Data("![".utf8)) != nil {
            parser.plugins.append(LibraryImageRewritingPlugin(
                documentURL: fileURL,
                libraryRootURL: library.rootURL
            ))
        }
        let outcome = parser.parseOutcome(decodedText)

        switch outcome {
        case .rejected(let diagnostic):
            switch diagnostic {
            case .inputTooLarge(let actual, let maxBytes):
                return LoadedDocument(
                    id: documentID,
                    fileURL: fileURL,
                    format: .markdown,
                    fileSizeBytes: Int64(data.count),
                    contentRevision: contentRevision,
                    sourceText: decodedText,
                    isTruncatedExcerpt: false,
                    parsedDocument: nil,
                    outline: [],
                    fallbackReason: .parserRejected(actualBytes: actual, limitBytes: maxBytes),
                    parseDiagnostics: ["Input exceeded parser limit (\(actual) > \(maxBytes) bytes)."]
                )
            case .maximumNestingDepthExceeded(let depth):
                return LoadedDocument(
                    id: documentID,
                    fileURL: fileURL,
                    format: .markdown,
                    fileSizeBytes: Int64(data.count),
                    contentRevision: contentRevision,
                    sourceText: decodedText,
                    isTruncatedExcerpt: false,
                    parsedDocument: nil,
                    outline: [],
                    fallbackReason: .readError("Maximum nesting depth \(depth) exceeded."),
                    parseDiagnostics: ["Maximum nesting depth \(depth) exceeded."]
                )
            }

        case .parsed(let documentNode, let diagnostics):
            let diagnosticMessages = diagnostics.map { diag -> String in
                switch diag {
                case .inputTooLarge(let actual, let maxBytes):
                    return "Input too large (\(actual) > \(maxBytes) bytes)."
                case .maximumNestingDepthExceeded(let depth):
                    return "Deeply nested Markdown truncated at depth \(depth)."
                }
            }

            if documentNode.children.isEmpty && !decodedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return LoadedDocument(
                    id: documentID,
                    fileURL: fileURL,
                    format: .markdown,
                    fileSizeBytes: Int64(data.count),
                    contentRevision: contentRevision,
                    sourceText: decodedText,
                    isTruncatedExcerpt: false,
                    parsedDocument: nil,
                    outline: [],
                    fallbackReason: .emptyDocument,
                    parseDiagnostics: diagnosticMessages
                )
            }

            let outline = extractOutline(from: documentNode)
            return LoadedDocument(
                id: documentID,
                fileURL: fileURL,
                format: .markdown,
                fileSizeBytes: Int64(data.count),
                contentRevision: contentRevision,
                sourceText: decodedText,
                isTruncatedExcerpt: false,
                parsedDocument: documentNode,
                outline: outline,
                fallbackReason: nil,
                parseDiagnostics: diagnosticMessages
            )
        }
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

    public static func extractOutline(from document: DocumentNode) -> [OutlineHeading] {
        var results: [OutlineHeading] = []
        var slugCounts: [String: Int] = [:]
        var stack: [(level: Int, title: String)] = []

        func walk(_ node: MarkdownNode) {
            if let header = node as? HeaderNode {
                let title = flattenPlainText(header).trimmingCharacters(in: .whitespacesAndNewlines)
                let displayTitle = title.isEmpty ? "Untitled Heading" : title
                let baseSlug = OutlineHeading.makeSlug(from: displayTitle)
                let count = slugCounts[baseSlug, default: 0]
                slugCounts[baseSlug] = count + 1
                let uniqueSlug = count == 0 ? baseSlug : "\(baseSlug)-\(count)"

                while let last = stack.last, last.level >= header.level {
                    stack.removeLast()
                }
                stack.append((level: header.level, title: displayTitle))
                let path = stack.map(\.title)

                results.append(
                    OutlineHeading(
                        index: results.count,
                        level: header.level,
                        title: displayTitle,
                        slug: uniqueSlug,
                        headingPath: path
                    )
                )
            }
            for child in node.children {
                walk(child)
            }
        }

        for child in document.children {
            walk(child)
        }
        return results
    }

    public static func flattenPlainText(_ node: MarkdownNode) -> String {
        if let text = node as? TextNode {
            return text.text
        }
        if let code = node as? InlineCodeNode {
            return code.code
        }
        if let image = node as? ImageNode {
            return image.altText ?? ""
        }
        return node.children.map { flattenPlainText($0) }.joined()
    }
}
