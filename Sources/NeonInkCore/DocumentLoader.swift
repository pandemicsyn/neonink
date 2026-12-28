import Darwin
import Foundation
import MarkdownKit

public extension DocumentFallbackReason {
    func bannerMessage(for format: DocumentFormat, isTruncatedExcerpt: Bool = false) -> String {
        let excerpt = "Showing up to the first 64 KiB of source."
        let tooLarge = format == .html ? "This HTML file is too large to preview." : "This document is too large to format."
        switch self {
        case .fileTooLarge(let actual, let limit):
            let actualMB = String(format: "%.2f MiB", Double(actual) / (1024 * 1024))
            let limitMB = String(format: "%.0f MiB", Double(limit) / (1024 * 1024))
            return "\(tooLarge) \(excerpt) (\(actualMB) file, \(limitMB) limit)"
        case .invalidUTF8:
            let detail = isTruncatedExcerpt ? excerpt : "Some characters may look different."
            return "Neon Ink can’t read this file as UTF-8 text. \(detail)"
        case .parserRejected(let actual, let limit):
            let detail = isTruncatedExcerpt ? excerpt : "Showing the source instead."
            return "\(tooLarge) \(detail) (\(actual) bytes, limit \(limit) bytes)"
        case .emptyDocument:
            return "There’s nothing to format. Showing the source."
        case .readError(let detail):
            return format == .html ? "Couldn’t open the HTML preview. Showing the source. \(detail)" : "Couldn’t format this document. Showing the source. \(detail)"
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
        return .richMarkdown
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
    package fileprivate(set) var dialect = MarkdownDialect()
    package fileprivate(set) var onlyHiddenComments = false
    public let parseDiagnostics: [String]

    /// Search indexes the unmodified note. Resolve a changed heading only
    /// when the title identifies a unique heading in this reader.
    package func readerSlug(indexed slug: String, title: String?) -> String {
        guard let title, !outline.contains(where: { $0.slug == slug && $0.title == title }),
              MarkdownPrefilter.hasBreak(title) || (dialect.hidesComments && MarkdownPrefilter.hasComment(title)) else { return slug }
        let visible = dialect.projection(of: title).text
            .replacingOccurrences(of: #"(?i)<br(?: ?/)?>"#, with: " ", options: .regularExpression)
        let matches = outline.filter { WhitespaceNormalizer.inline($0.title) == WhitespaceNormalizer.inline(visible) }
        return matches.count == 1 ? matches[0].slug : slug
    }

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
    private let allowAssets: Bool
    public let libraryRootURL: URL

    public init(documentURL: URL, libraryRootURL: URL, allowAssets: Bool = true) {
        self.allowAssets = allowAssets
        self.documentURL = documentURL
        self.libraryRootURL = libraryRootURL
    }

    public func visit(_ nodes: [MarkdownNode]) -> [MarkdownNode] {
        // Follow the library root's system aliases (such as /var), but never
        // follow links within a Markdown image path.
        let root = LibraryFileSystem.canonicalDirectoryURL(for: libraryRootURL)
        let directory = allowAssets ? Darwin.open(root.path, O_SEARCH | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW) : -1
        defer { if directory >= 0 { Darwin.close(directory) } }
        return AST.transform(nodes) { node in
            guard let image = node as? ImageNode, let rawSource = image.source else {
                return .unchanged
            }
            // Preserve the logical URL even when only a legacy placeholder exists.
            // Rendering validates the path against the live library before decoding.
            if directory >= 0, let source = LibraryFileSystem.relativePath(from: libraryRootURL, to: documentURL),
               let path = MarkdownAttachment.path(rawSource, from: source, image: true) {
                let resolved = root.appendingPathComponent(path, isDirectory: false)
                // Reject symlinks without relying on case-sensitive string comparisons.
                // Leave other errors to scoped lookup so Read can explain denied access.
                let allowed = try? ICloudDrive.withoutMaterializing {
                    var info = stat()
                    if fstatat(directory, path, &info, AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH) == 0 { return true }
                    return [ENOENT, EACCES, EPERM, EDEADLK].contains(errno)
                }
                guard allowed == true else {
                    return .skipChildren(ImageNode(range: image.range, source: nil, altText: image.altText ?? rawSource, title: image.title))
                }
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
        let maxRenderBytes = max(0, maxRenderBytes)
        let source = try ICloudDrive.withoutMaterializing {
            guard let url = LibraryFileSystem.resolveDocumentURL(for: documentID, in: library) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            guard ICloudDrive.current.metadata(at: url).isLocal else { throw CocoaError(.fileReadUnknown) }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            return try DocumentSource.load(documentID: documentID, fileURL: url, handle: handle, maxRenderBytes: maxRenderBytes)
        }

        let dialect = source.id.format == .markdown && source.fallbackReason == nil
            ? ObsidianSettings.dialect(in: library) : MarkdownDialect()
        return parse(source, in: library, maxRenderBytes: maxRenderBytes, allowAssets: true, dialect: dialect)
    }

    /// Read an unsaved note as the reader will once it's saved. Files outside
    /// a library use ordinary Markdown.
    package static func preview(_ text: String, path: String, in library: LibraryRecord?) -> LoadedDocument {
        let home = library ?? LibraryRecord(displayName: "", rootPath: "/")
        let source = DocumentSource.buffer(text, documentID: DocumentID(libraryID: home.id, relativePath: path.isEmpty ? "Note.md" : path),
                                           fileURL: home.rootURL.appendingPathComponent(path))
        return parse(source, in: home, maxRenderBytes: defaultMaxRenderBytes, allowAssets: library != nil,
                     dialect: library.map(ObsidianSettings.dialect) ?? .init())
    }

    /// Read a note's headings for link suggestions. Links and moved or replaced
    /// folders fail here, because the text goes into another note's editor.
    package static func headingSource(at path: String, in library: LibraryRecord) throws -> LoadedDocument {
        let text = try ICloudDrive.withoutMaterializing {
            guard ICloudDrive.current.metadata(at: library.rootURL.appendingPathComponent(path)).isLocal else { throw CocoaError(.fileReadUnknown) }
            let raw = try PinnedFileAccess.readRaw(library: library, path: path, maxBytes: defaultMaxRenderBytes,
                                                   expectedRootIdentity: library.rootIdentity)
            guard raw.path == path, raw.format == .markdown else { throw CocoaError(.fileReadNoPermission) }
            guard let text = String(data: raw.data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
            return text
        }
        try Task.checkCancellation()
        return preview(text, path: path, in: library)
    }

    /// Open exactly one leaf under the chosen directory, even if a symlink replaces it after selection.
    package static func loadStandalone(documentID: DocumentID, in library: LibraryRecord) throws -> LoadedDocument {
        guard let identity = library.rootIdentity, documentID.libraryID == library.id,
              documentID.fileName == documentID.relativePath, documentID.format == .markdown else {
            throw CocoaError(.fileReadNoPermission)
        }
        let root = try PinnedFileAccess.openPinnedRoot(for: library, expectedRootIdentity: identity)
        defer { root.close() }
        let fd = LocalFileAccess.openat(root.fd, documentID.fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard DocumentWritePathGuard.regularFileIdentity(of: fd) != nil else { throw CocoaError(.fileReadNoPermission) }
        let file = library.rootURL.appendingPathComponent(documentID.fileName)
        let source = try LocalFileAccess.withContents(of: fd, or: CocoaError(.fileReadUnknown)) {
            try DocumentSource.load(documentID: documentID, fileURL: file, handle: handle, maxRenderBytes: defaultMaxRenderBytes)
        }
        return parse(source, in: library, maxRenderBytes: defaultMaxRenderBytes, allowAssets: false)
    }

    private static func parse(_ source: DocumentSource, in library: LibraryRecord, maxRenderBytes: Int, allowAssets: Bool, dialect: MarkdownDialect = .init()) -> LoadedDocument {
        var onlyHiddenComments = false
        func loaded(
            document: DocumentNode? = nil,
            fallback: DocumentFallbackReason? = nil,
            diagnostics: [String] = []
        ) -> LoadedDocument {
            var result = LoadedDocument(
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
            result.dialect = dialect
            result.onlyHiddenComments = onlyHiddenComments
            return result
        }

        guard source.fallbackReason == nil, source.id.format == .markdown else {
            return loaded(fallback: source.fallbackReason)
        }

        let original = MarkdownMetadata.body(from: source.sourceText)
        let projection = dialect.projection(of: original)
        onlyHiddenComments = projection.text.utf8.count < original.utf8.count && projection.text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ">"))).isEmpty
        let body = ReadingBreaks.separateBlocks(projection.readerMarkdown)
        var parser = MarkdownSource.parser(maxBytes: maxRenderBytes)
        if MarkdownPrefilter.hasBreak(body) || (dialect.hidesComments && body.utf8.contains(where: { $0 == 10 || $0 == 13 })) {
            parser.plugins.append(ReadingBreaks(body, dialect: dialect))
        }
        let hasTags = MarkdownPrefilter.hasTagCandidate(body)
        if hasTags || MarkdownPrefilter.hasWikiMarker(body) { parser.plugins.append(WikiPlugin(body, includeTags: hasTags)) }
        // Both inline and reference Markdown images start with ![.
        // Skip a full AST rewrite pass when that
        // marker is absent, especially on large prose-only notes.
        if source.containsImageMarker {
            parser.plugins.append(LibraryImageRewritingPlugin(
                documentURL: source.fileURL,
                libraryRootURL: library.rootURL, allowAssets: allowAssets
            ))
        }
        if MarkdownPrefilter.mayHaveNoteLink(body), body.range(of: "neonink://open?", options: .caseInsensitive) != nil {
            parser.plugins.append(ReaderNoteLinks(source: body))
        }
        let outcome = parser.parseOutcome(body)

        switch outcome {
        case .rejected(let diagnostic):
            switch diagnostic {
            case .inputTooLarge(let actual, let maxBytes):
                return loaded(
                    fallback: .parserRejected(actualBytes: actual, limitBytes: maxBytes),
                    diagnostics: ["Input exceeded parser limit (\(actual) > \(maxBytes) bytes)."]
                )
            case .maximumNestingDepthExceeded(let depth):
                return loaded(
                    fallback: .readError("The document has too many nested sections."),
                    diagnostics: ["Maximum nesting depth \(depth) exceeded."]
                )
            }

        case .parsed(let documentNode, let diagnostics):
            let diagnosticMessages = parsedDiagnosticMessages(diagnostics)

            if documentNode.children.isEmpty && !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return loaded(fallback: .emptyDocument, diagnostics: diagnosticMessages)
            }

            return loaded(document: documentNode, diagnostics: diagnosticMessages)
        }
    }

    /// Messages for a document that still parsed. Rejections explain themselves separately.
    static func parsedDiagnosticMessages(_ diagnostics: [MarkdownParser.Diagnostic]) -> [String] {
        diagnostics.map { diagnostic in
            switch diagnostic {
            case .inputTooLarge(let actual, let maxBytes):
                return "Input too large (\(actual) > \(maxBytes) bytes)."
            case .maximumNestingDepthExceeded(let depth):
                return "Deeply nested Markdown truncated at depth \(depth)."
            }
        }
    }

    public static func extractOutline(from document: DocumentNode) -> [OutlineHeading] {
        var results: [OutlineHeading] = []
        var slugs = MarkdownSource.HeadingSlugs()
        var stack: [(level: Int, title: String)] = []

        func walk(_ node: MarkdownNode) {
            if let header = node as? HeaderNode {
                let title = flattenPlainText(header).replacingOccurrences(of: "\u{2028}", with: " ").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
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
