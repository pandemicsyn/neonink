import Foundation
import MarkdownKit

public extension DocumentFallbackReason {
    var title: String {
        bannerMessage(for: .markdown)
    }

    func bannerMessage(for format: DocumentFormat) -> String {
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
    public static let defaultMaxRenderBytes = DocumentSource.defaultMaxRenderBytes
    public static let fallbackExcerptBytes = DocumentSource.fallbackExcerptBytes

    public static func load(
        documentID: DocumentID,
        in library: LibraryRecord,
        maxRenderBytes: Int = defaultMaxRenderBytes
    ) throws -> LoadedDocument {
        let source = try DocumentSource.load(documentID: documentID, in: library, maxRenderBytes: maxRenderBytes)

        func loaded(
            document: DocumentNode? = nil,
            fallback: DocumentFallbackReason? = nil,
            diagnostics: [String] = []
        ) -> LoadedDocument {
            LoadedDocument(
                id: source.id,
                fileURL: source.fileURL,
                format: source.id.format,
                fileSizeBytes: source.fileSizeBytes,
                contentRevision: source.contentRevision,
                sourceText: source.sourceText,
                isTruncatedExcerpt: source.isTruncatedExcerpt,
                parsedDocument: document,
                outline: document.map(extractOutline) ?? [],
                fallbackReason: fallback,
                parseDiagnostics: diagnostics
            )
        }

        guard source.fallbackReason == nil, source.id.format == .markdown else {
            return loaded(fallback: source.fallbackReason)
        }

        let decodedText = source.sourceText
        var parser = MarkdownSource.parser(maxBytes: maxRenderBytes)
        // Both inline and reference Markdown images start with ![. No other
        // plugin runs before this one. Skip a full AST rewrite pass when that
        // marker is absent, especially on large prose-only notes.
        if source.containsImageMarker {
            parser.plugins.append(LibraryImageRewritingPlugin(
                documentURL: source.fileURL,
                libraryRootURL: library.rootURL
            ))
        }
        let outcome = parser.parseOutcome(decodedText)

        switch outcome {
        case .rejected(let diagnostic):
            switch diagnostic {
            case .inputTooLarge(let actual, let maxBytes):
                return loaded(
                    fallback: .parserRejected(actualBytes: actual, limitBytes: maxBytes),
                    diagnostics: ["Input exceeded parser limit (\(actual) > \(maxBytes) bytes)."]
                )
            case .maximumNestingDepthExceeded(let depth):
                let message = "Maximum nesting depth \(depth) exceeded."
                return loaded(fallback: .readError(message), diagnostics: [message])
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
                return loaded(fallback: .emptyDocument, diagnostics: diagnosticMessages)
            }

            return loaded(document: documentNode, diagnostics: diagnosticMessages)
        }
    }

    public static func extractOutline(from document: DocumentNode) -> [OutlineHeading] {
        var results: [OutlineHeading] = []
        var slugs = MarkdownSource.HeadingSlugs()
        var stack: [(level: Int, title: String)] = []

        func walk(_ node: MarkdownNode) {
            if let header = node as? HeaderNode {
                let title = flattenPlainText(header).trimmingCharacters(in: .whitespacesAndNewlines)
                let displayTitle = title.isEmpty ? "Untitled Heading" : title
                let uniqueSlug = slugs.next(for: displayTitle)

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
