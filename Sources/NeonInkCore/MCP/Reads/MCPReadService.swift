import Foundation

/// Read-only MCP document discovery, revision-bound reads, Markdown outlines/sections,
/// live search, and scoped backlinks over pre-authorized `LibraryRecord` values.
///
/// Operates directly against live files on disk using pinned directory descriptors and
/// `O_NOFOLLOW` traversal, completely independent of the Mac app and its SQLite caches.
public enum MCPReadService {
    /// Default maximum file size read into memory (64 MiB).
    public static let defaultMaxFileBytes: Int = 64 * 1024 * 1024

    // MARK: - Core Required Contract

    /// Reads the raw bytes of a valid Markdown or HTML document inside `library`.
    /// Enforces relative-path safety, exclusions, no-symlink traversal, regular-file checks,
    /// and supported format checks.
    public static func read(library: LibraryRecord, path: String) throws -> Data {
        try readRaw(library: library, path: path).data
    }

    /// Resolves an opaque, revision-bound `sectionID` to its exact UTF-8 byte range inside `data`.
    /// The range includes the section's heading and nested content up to the next heading of the
    /// same or higher level (or end of document).
    ///
    /// Throws `MCPReadError.staleRevision` if `data`'s SHA-256 revision differs from `sectionID`,
    /// `MCPReadError.invalidUTF8` if `data` is not valid UTF-8, or `MCPReadError.invalidSectionID`
    /// if `sectionID` is malformed or does not match the document structure.
    public static func sectionRange(in data: Data, sectionID: String) throws -> Range<Int> {
        let resolved = try MCPMarkdownSectionParser.resolveSection(in: data, sectionID: sectionID)
        return resolved.section.byteRange
    }

    // MARK: - Raw & Full Document Reads

    /// Reads raw bytes together with computed lowercase SHA-256 revision, canonical on-disk
    /// relative path, and format from one pinned file descriptor read.
    public static func readRaw(
        library: LibraryRecord,
        path: String,
        maxBytes: Int = defaultMaxFileBytes
    ) throws -> MCPRawDocument {
        try MCPFileAccess.readRaw(library: library, path: path, maxBytes: maxBytes, expectedRootIdentity: library.rootIdentity)
    }

    /// Resolves the canonical on-disk relative path (exact on-disk casing and NFC normalization)
    /// for a valid, non-excluded, non-package regular Markdown or HTML document inside `library`.
    public static func canonicalPath(
        library: LibraryRecord,
        path: String
    ) throws -> String {
        try MCPFileAccess.canonicalRelativePath(library: library, path: path)
    }

    /// Reads a UTF-8 Markdown or HTML document along with its live SHA-256 revision.
    /// If `expectedRevision` is supplied and differs from disk, throws `MCPReadError.staleRevision`.
    public static func readDocument(
        library: LibraryRecord,
        path: String,
        expectedRevision: String? = nil,
        maxBytes: Int = defaultMaxFileBytes
    ) throws -> MCPDocumentReadResult {
        let raw = try MCPFileAccess.readRaw(library: library, path: path, maxBytes: maxBytes, expectedRootIdentity: library.rootIdentity)
        if let expectedRevision, expectedRevision != raw.revision {
            throw MCPReadError.staleRevision(
                expectedRevision: expectedRevision,
                actualRevision: raw.revision
            )
        }
        guard let content = String(data: raw.data, encoding: .utf8) else {
            throw MCPReadError.invalidUTF8(path: raw.path)
        }
        return MCPDocumentReadResult(
            libraryID: library.id,
            path: raw.path,
            revision: raw.revision,
            format: raw.format,
            byteCount: raw.byteCount,
            content: content
        )
    }

    // MARK: - Discovery

    /// Lists valid Markdown and HTML documents within a single pre-authorized library.
    public static func listDocuments(
        in library: LibraryRecord,
        pathPrefix: String? = nil,
        format: DocumentFormat? = nil,
        includeRevisions: Bool = true,
        limit: Int = 200,
        offset: Int = 0
    ) throws -> MCPDocumentListResult {
        try listDocuments(
            in: [library],
            libraryID: library.id,
            pathPrefix: pathPrefix,
            format: format,
            includeRevisions: includeRevisions,
            limit: limit,
            offset: offset
        )
    }

    /// Lists valid Markdown and HTML documents across the supplied pre-authorized libraries.
    /// Live disk enumeration; never consults app state or cached indexes.
    public static func listDocuments(
        in libraries: [LibraryRecord],
        libraryID: UUID? = nil,
        pathPrefix: String? = nil,
        format: DocumentFormat? = nil,
        includeRevisions: Bool = true,
        limit: Int = 200,
        offset: Int = 0
    ) throws -> MCPDocumentListResult {
        let validatedPrefix = try MCPFileAccess.validateOptionalPathPrefix(pathPrefix)
        let selectedLibraries = try selectLibraries(from: libraries, libraryID: libraryID)

        struct PendingItem {
            let library: LibraryRecord
            let file: MCPFileAccess.DiscoveredFile
        }

        var allPending: [PendingItem] = []
        var incomplete = false
        for library in selectedLibraries {
            let pinnedRoot: MCPFileAccess.PinnedRoot
            do {
                pinnedRoot = try MCPFileAccess.openPinnedRoot(for: library, expectedRootIdentity: library.rootIdentity)
            } catch {
                if libraryID != nil {
                    throw error
                }
                incomplete = true
                continue
            }
            defer { pinnedRoot.close() }

            let files: [MCPFileAccess.DiscoveredFile]
            do {
                files = try MCPFileAccess.discoverDocuments(
                    under: pinnedRoot,
                    exclusions: library.exclusions,
                    pathPrefix: validatedPrefix,
                    formatFilter: format,
                    onIncomplete: { incomplete = true }
                )
            } catch {
                if libraryID != nil {
                    throw error
                }
                incomplete = true
                continue
            }
            for file in files {
                allPending.append(PendingItem(library: library, file: file))
            }
        }

        allPending.sort { lhs, rhs in
            if lhs.library.id != rhs.library.id {
                return lhs.library.id.uuidString < rhs.library.id.uuidString
            }
            return lhs.file.relativePath < rhs.file.relativePath
        }

        let totalCount = allPending.count
        let clampedOffset = max(0, offset)
        let clampedLimit = max(0, limit)

        guard clampedLimit > 0, clampedOffset < totalCount else {
            return MCPDocumentListResult(
                documents: [],
                totalCount: totalCount,
                hasMore: clampedOffset < totalCount,
                incomplete: incomplete
            )
        }

        let endIndex = min(totalCount, clampedOffset + clampedLimit)
        let pageSlice = allPending[clampedOffset..<endIndex]
        let hasMore = endIndex < totalCount

        // Group pinned roots per library on the requested page to hash efficiently when needed.
        var pinnedByLibrary: [UUID: MCPFileAccess.PinnedRoot] = [:]
        defer {
            for root in pinnedByLibrary.values {
                root.close()
            }
        }

        var summaries: [MCPDocumentSummary] = []
        summaries.reserveCapacity(pageSlice.count)

        for entry in pageSlice {
            var revision: String?
            if includeRevisions {
                let pinnedRoot: MCPFileAccess.PinnedRoot
                if let existing = pinnedByLibrary[entry.library.id] {
                    pinnedRoot = existing
                } else if let opened = try? MCPFileAccess.openPinnedRoot(for: entry.library, expectedRootIdentity: entry.library.rootIdentity) {
                    pinnedByLibrary[entry.library.id] = opened
                    pinnedRoot = opened
                } else {
                    incomplete = true
                    continue
                }
                revision = try? MCPFileAccess.hashFileUnderPinnedRoot(
                    pinnedRoot: pinnedRoot,
                    library: entry.library,
                    path: entry.file.relativePath
                )
                // A confirmed offloaded file still occupies its page in the listing. Never
                // manufacture a revision, or turn an unrelated read failure into a summary.
                if revision == nil, !ICloudDrive.current.metadata(in: entry.library, relativePath: entry.file.relativePath).needsDownload {
                    incomplete = true
                    continue
                }
            }

            summaries.append(
                MCPDocumentSummary(
                    libraryID: entry.library.id,
                    path: entry.file.relativePath,
                    title: fallbackTitle(forPath: entry.file.relativePath),
                    format: entry.file.format,
                    byteCount: entry.file.fileSize,
                    modifiedAt: entry.file.modifiedAt,
                    revision: revision
                )
            )
        }

        return MCPDocumentListResult(
            documents: summaries,
            totalCount: totalCount,
            hasMore: hasMore,
            incomplete: incomplete
        )
    }

    // MARK: - Outline

    /// Extracts a revision-bound outline for a document in `library`.
    /// For Markdown documents, every section carries an opaque revision-bound `sectionID`
    /// and disambiguating context (`headingPath`, `occurrenceIndex`, line/byte bounds, `preview`).
    /// For HTML documents, returns the live revision and title with an empty `sections` array.
    public static func outline(
        library: LibraryRecord,
        path: String,
        expectedRevision: String? = nil,
        maxBytes: Int = defaultMaxFileBytes
    ) throws -> MCPOutlineResult {
        let raw = try MCPFileAccess.readRaw(library: library, path: path, maxBytes: maxBytes, expectedRootIdentity: library.rootIdentity)
        if let expectedRevision, expectedRevision != raw.revision {
            throw MCPReadError.staleRevision(
                expectedRevision: expectedRevision,
                actualRevision: raw.revision
            )
        }
        return try outline(
            in: raw.data,
            libraryID: library.id,
            path: raw.path,
            format: raw.format
        )
    }

    /// Pure in-memory outline extraction from raw document bytes.
    public static func outline(
        in data: Data,
        libraryID: UUID,
        path: String,
        format: DocumentFormat = .markdown
    ) throws -> MCPOutlineResult {
        let fallback = fallbackTitle(forPath: path)
        switch format {
        case .markdown:
            let parsed = try MCPMarkdownSectionParser.parse(
                data: data,
                fallbackTitle: fallback,
                pathForError: path
            )
            return MCPOutlineResult(
                libraryID: libraryID,
                path: path,
                revision: parsed.revision,
                format: .markdown,
                title: parsed.title,
                sections: parsed.sections
            )
        case .html:
            guard let source = String(data: data, encoding: .utf8) else {
                throw MCPReadError.invalidUTF8(path: path)
            }
            let revision = DocumentRevisionHasher.sha256Hex(data: data)
            let extracted = MCPHTMLTextExtractor.extract(from: source, fallbackTitle: fallback)
            return MCPOutlineResult(
                libraryID: libraryID,
                path: path,
                revision: revision,
                format: .html,
                title: extracted.title,
                sections: []
            )
        }
    }

    // MARK: - Section Reads

    /// Reads a single Markdown section identified by its opaque, revision-bound `sectionID`.
    /// Rejects stale revisions, malformed section IDs, and non-Markdown documents.
    public static func readSection(
        library: LibraryRecord,
        path: String,
        sectionID: String,
        expectedRevision: String? = nil,
        maxBytes: Int = defaultMaxFileBytes
    ) throws -> MCPSectionReadResult {
        let raw = try MCPFileAccess.readRaw(library: library, path: path, maxBytes: maxBytes, expectedRootIdentity: library.rootIdentity)
        guard raw.format == .markdown else {
            throw MCPReadError.unsupportedOperation(
                "Section reads are only supported for Markdown documents."
            )
        }
        if let expectedRevision, expectedRevision != raw.revision {
            throw MCPReadError.staleRevision(
                expectedRevision: expectedRevision,
                actualRevision: raw.revision
            )
        }

        let resolved = try MCPMarkdownSectionParser.resolveSection(
            in: raw.data,
            sectionID: sectionID,
            pathForError: raw.path
        )
        let slice = raw.data[resolved.section.byteRange]
        guard let content = String(data: slice, encoding: .utf8) else {
            throw MCPReadError.invalidUTF8(path: raw.path)
        }

        return MCPSectionReadResult(
            libraryID: library.id,
            path: raw.path,
            revision: resolved.revision,
            section: resolved.section,
            content: content
        )
    }

    // MARK: - Live Search

    /// Performs live, revision-bound full-text search across the supplied pre-authorized libraries.
    /// Never consults the app's SQLite index; skips symlinks, exclusions, non-regular files,
    /// and unsupported formats consistently.
    public static func search(
        query: String,
        in libraries: [LibraryRecord],
        libraryID: UUID? = nil,
        pathPrefix: String? = nil,
        format: DocumentFormat? = nil,
        limit: Int = 50,
        maxFileBytes: Int = defaultMaxFileBytes
    ) throws -> MCPSearchResult {
        let validatedPrefix = try MCPFileAccess.validateOptionalPathPrefix(pathPrefix)
        let selectedLibraries = try selectLibraries(from: libraries, libraryID: libraryID)

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty, !trimmedQuery.utf8.contains(0), limit > 0 else {
            return MCPSearchResult(query: query, hits: [], totalMatches: 0, truncated: false)
        }

        let normalizedQuery = foldForSearch(trimmedQuery)
        let queryTerms = tokenizeForSearch(normalizedQuery)
        guard !normalizedQuery.isEmpty, !queryTerms.isEmpty else {
            return MCPSearchResult(query: query, hits: [], totalMatches: 0, truncated: false)
        }

        var allHits: [MCPSearchHit] = []

        for library in selectedLibraries {
            let pinnedRoot: MCPFileAccess.PinnedRoot
            do {
                pinnedRoot = try MCPFileAccess.openPinnedRoot(for: library, expectedRootIdentity: library.rootIdentity)
            } catch {
                if libraryID != nil {
                    throw error
                }
                continue
            }
            defer { pinnedRoot.close() }

            let files: [MCPFileAccess.DiscoveredFile]
            do {
                files = try MCPFileAccess.discoverDocuments(
                    under: pinnedRoot,
                    exclusions: library.exclusions,
                    pathPrefix: validatedPrefix,
                    formatFilter: format
                )
            } catch {
                if libraryID != nil {
                    throw error
                }
                continue
            }

            for file in files {
                let components = LibraryFileSystem.pathComponents(file.relativePath)
                guard let raw = try? MCPFileAccess.readRawUnderPinnedRoot(
                    pinnedRoot: pinnedRoot,
                    library: library,
                    path: file.relativePath,
                    components: components,
                    format: file.format,
                    maxBytes: maxFileBytes
                ) else {
                    continue
                }

                if let hit = evaluateSearchMatch(
                    raw: raw,
                    normalizedQuery: normalizedQuery,
                    queryTerms: queryTerms
                ) {
                    allHits.append(hit)
                }
            }
        }

        allHits.sort { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            if lhs.libraryID != rhs.libraryID {
                return lhs.libraryID.uuidString < rhs.libraryID.uuidString
            }
            return lhs.path < rhs.path
        }

        let totalMatches = allHits.count
        let clampedLimit = max(0, limit)
        let truncated = totalMatches > clampedLimit
        let returnedHits = Array(allHits.prefix(clampedLimit))

        return MCPSearchResult(
            query: query,
            hits: returnedHits,
            totalMatches: totalMatches,
            truncated: truncated
        )
    }

    // MARK: - Live Scoped Backlinks

    /// Finds all live documents within `library` that link to `path`.
    /// Validates `path` strictly within `library`, scans only `library`, never follows symlinks,
    /// and never exposes excluded or out-of-scope link targets.
    public static func backlinks(
        library: LibraryRecord,
        path: String,
        limit: Int = 100,
        maxFileBytes: Int = defaultMaxFileBytes
    ) throws -> MCPBacklinksResult {
        let (targetComponents, targetFormat) = try MCPFileAccess.validateDocumentPath(
            path,
            exclusions: library.exclusions
        )
        let pinnedRoot = try MCPFileAccess.openPinnedRoot(for: library, expectedRootIdentity: library.rootIdentity)
        defer { pinnedRoot.close() }

        // Validate target exists as a non-excluded, non-symlink regular file and capture its live revision.
        let targetRaw = try MCPFileAccess.readRawUnderPinnedRoot(
            pinnedRoot: pinnedRoot,
            library: library,
            path: path,
            components: targetComponents,
            format: targetFormat,
            maxBytes: maxFileBytes
        )

        let canonicalTargetPath = targetRaw.path

        var incomplete = false
        let files = try MCPFileAccess.discoverDocuments(
            under: pinnedRoot, exclusions: library.exclusions, onIncomplete: { incomplete = true }
        )
        var paths = Set(files.map(\.relativePath))
        paths.insert(canonicalTargetPath)

        func read(_ file: MCPFileAccess.DiscoveredFile) -> RawDocument? {
            if file.relativePath == canonicalTargetPath { return targetRaw }
            return try? MCPFileAccess.readRawUnderPinnedRoot(
                pinnedRoot: pinnedRoot, library: library, path: file.relativePath,
                components: LibraryFileSystem.pathComponents(file.relativePath),
                format: file.format, maxBytes: maxFileBytes
            )
        }

        // Resolve only after seeing aliases from later documents too. Keep the
        // inventory, never a library's worth of bodies or parsed syntax trees.
        var aliases: [String: [String]] = [:]
        var sources: [String: (revision: String, headerBytes: Int)] = [:]
        for file in files where file.format == .markdown {
            try Task.checkCancellation()
            guard let raw = read(file), let text = String(data: raw.data, encoding: .utf8) else {
                incomplete = true
                continue
            }
            let header = MarkdownMetadata.frontmatterRange(in: text)
            if let header {
                aliases[file.relativePath] = MarkdownMetadata.extract(from: String(text[header])).aliases
            }
            // Only possible link sources need a second pinned read.
            if text.utf8.contains(UInt8(ascii: "[")) || text.utf8.contains(UInt8(ascii: "<")) {
                sources[file.relativePath] = (raw.revision, header.map { text[$0].utf8.count } ?? 0)
            }
        }
        let wiki = WikiIndex(paths: paths, aliases: aliases)
        func pathKey(_ path: String) -> String {
            pinnedRoot.isCaseSensitiveVolume ? path : path.lowercased()
        }
        let inventory = Dictionary(grouping: paths, by: pathKey)
        var entries: [MCPBacklinkEntry] = []
        var totalCount = 0
        for file in files where file.relativePath != canonicalTargetPath {
            try Task.checkCancellation()
            let source = sources[file.relativePath]
            if file.format == .markdown, source == nil { continue }
            guard let raw = read(file), file.format == .html || raw.revision == source?.revision else {
                incomplete = true
                continue
            }
            let links: [MCPMarkdownSectionParser.ExtractedLink]
            let title: String
            let fallback = fallbackTitle(forPath: file.relativePath)
            switch file.format {
            case .markdown:
                guard let extracted = MCPMarkdownSectionParser.extractLinks(from: raw.data, headerBytes: source?.headerBytes ?? 0, fallbackTitle: fallback) else {
                    incomplete = true
                    continue
                }
                title = extracted.title
                links = extracted.links
            case .html:
                guard let text = String(data: raw.data, encoding: .utf8) else {
                    incomplete = true
                    continue
                }
                let extracted = MCPHTMLTextExtractor.extract(from: text, fallbackTitle: fallback)
                title = extracted.title
                links = extracted.links
            }

            var references: [MCPBacklinkReference] = []
            var referencesTruncated = false
            for link in links {
                let href: String
                let fragment: String?
                if link.isWiki, let note = WikiLink.decode(link.rawHref) {
                    guard !note.isAttachmentEmbed, wiki.targets(note, from: file.relativePath) == [canonicalTargetPath] else { continue }
                    href = note.raw
                    fragment = note.heading
                } else {
                    guard let resolved = resolveInLibraryLink(rawHref: link.rawHref, fromPath: file.relativePath,
                                                              matches: { inventory[pathKey($0)] ?? [] }),
                        resolved.targetPath == canonicalTargetPath else { continue }
                    href = link.rawHref
                    fragment = resolved.fragment
                }
                guard references.count < 16 else {
                    referencesTruncated = true
                    break
                }
                if link.line == 0 { incomplete = true }
                func bounded(_ string: String) -> String {
                    guard string.utf8.count > 512 else { return string }
                    referencesTruncated = true
                    var end = string.utf8.index(string.startIndex, offsetBy: 509)
                    while end.samePosition(in: string.unicodeScalars) == nil { string.utf8.formIndex(before: &end) }
                    return String(string.unicodeScalars[..<end]) + "…"
                }
                references.append(MCPBacklinkReference(rawHref: bounded(href), fragment: fragment.map(bounded),
                                                       line: link.line, context: bounded(link.context)))
            }
            guard !references.isEmpty else { continue }
            totalCount += 1
            // Pinned discovery returns paths in sorted order.
            guard entries.count < limit else { continue }
            incomplete = incomplete || referencesTruncated
            entries.append(MCPBacklinkEntry(
                libraryID: library.id, path: file.relativePath, revision: raw.revision, format: file.format,
                title: String(title.unicodeScalars.prefix(256)), references: references, referencesTruncated: referencesTruncated
            ))
        }

        return MCPBacklinksResult(
            libraryID: library.id,
            path: canonicalTargetPath,
            revision: targetRaw.revision,
            backlinks: entries,
            totalCount: totalCount,
            truncated: totalCount > entries.count,
            incomplete: incomplete || totalCount > entries.count
        )
    }

    // MARK: - Private Helpers

    private static func selectLibraries(
        from libraries: [LibraryRecord],
        libraryID: UUID?
    ) throws -> [LibraryRecord] {
        var uniqueByID: [UUID: LibraryRecord] = [:]
        for library in libraries where uniqueByID[library.id] == nil {
            uniqueByID[library.id] = library
        }

        if let libraryID {
            guard let match = uniqueByID[libraryID] else {
                throw MCPReadError.libraryUnavailable(libraryID: libraryID)
            }
            return [match]
        }

        return uniqueByID.values.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    private static func fallbackTitle(forPath relativePath: String) -> String {
        let name = (relativePath as NSString).lastPathComponent
        let stem = (name as NSString).deletingPathExtension
        return stem.isEmpty ? name : stem
    }

    // MARK: - Search Scoring & Snippet Extraction

    private static func evaluateSearchMatch(
        raw: MCPRawDocument,
        normalizedQuery: String,
        queryTerms: [String]
    ) -> MCPSearchHit? {
        let fallback = fallbackTitle(forPath: raw.path)

        switch raw.format {
        case .markdown:
            guard let parsed = try? MCPMarkdownSectionParser.parse(
                data: raw.data,
                fallbackTitle: fallback,
                pathForError: raw.path
            ) else {
                return nil
            }
            return scoreMarkdownDocument(
                raw: raw,
                parsed: parsed,
                normalizedQuery: normalizedQuery,
                queryTerms: queryTerms
            )
        case .html:
            guard let sourceText = String(data: raw.data, encoding: .utf8) else {
                return nil
            }
            let extracted = MCPHTMLTextExtractor.extract(
                from: sourceText,
                fallbackTitle: fallback
            )
            return scoreHTMLDocument(
                raw: raw,
                extracted: extracted,
                normalizedQuery: normalizedQuery,
                queryTerms: queryTerms
            )
        }
    }

    private static func scoreMarkdownDocument(
        raw: MCPRawDocument,
        parsed: MCPMarkdownSectionParser.ParsedDocument,
        normalizedQuery: String,
        queryTerms: [String]
    ) -> MCPSearchHit? {
        let foldedTitle = foldForSearch(parsed.title)
        let foldedPath = foldForSearch(raw.path)
        let foldedText = foldForSearch(parsed.text)

        let hasExactPhrase = foldedTitle.contains(normalizedQuery)
            || foldedPath.contains(normalizedQuery)
            || foldedText.contains(normalizedQuery)

        let combinedForTerms = foldedTitle + "\n" + foldedPath + "\n" + foldedText
        let hasAllTerms = queryTerms.allSatisfy { combinedForTerms.contains($0) }

        guard hasExactPhrase || hasAllTerms else { return nil }

        var score = 0
        if foldedTitle.contains(normalizedQuery) {
            score += 100
        }
        if foldedPath.contains(normalizedQuery) {
            score += 25
        }

        // Check headings for best section match
        var matchedSection: MCPOutlineSection?
        var bestHeadingScore = 0
        for section in parsed.sections {
            let foldedHeading = foldForSearch(section.title)
            var headingScore = 0
            if foldedHeading.contains(normalizedQuery) {
                headingScore += 60
            } else if queryTerms.allSatisfy({ foldedHeading.contains($0) }) {
                headingScore += 35
            } else {
                let termHits = queryTerms.filter { foldedHeading.contains($0) }.count
                headingScore += termHits * 10
            }
            if headingScore > bestHeadingScore {
                bestHeadingScore = headingScore
                matchedSection = section
            }
        }
        score += bestHeadingScore

        // Find best matching line for snippet & enclosing section
        var bestLine: MCPMarkdownSectionParser.UTF8Line?
        var bestLineScore = 0
        var matchingLineCount = 0

        for line in parsed.lines {
            let foldedLine = foldForSearch(line.text)
            guard !foldedLine.isEmpty else { continue }
            var lineScore = 0
            if foldedLine.contains(normalizedQuery) {
                lineScore += 40
            }
            let termHits = queryTerms.filter { foldedLine.contains($0) }.count
            if termHits > 0 {
                lineScore += termHits * 12
                if termHits == queryTerms.count {
                    lineScore += 15
                }
            }
            if lineScore > 0 {
                matchingLineCount += 1
                if lineScore > bestLineScore {
                    bestLineScore = lineScore
                    bestLine = line
                }
            }
        }

        if foldedText.contains(normalizedQuery) {
            score += 30
        }
        score += min(20, matchingLineCount * 2)
        if score == 0 {
            score = 10
        }

        // Resolve enclosing section for best matching line if heading didn't match directly
        let finalSection: MCPOutlineSection?
        let matchedLineNumber: Int?
        let snippet: String

        if let bestLine {
            matchedLineNumber = bestLine.lineNumber
            snippet = makeSearchSnippet(from: bestLine.text, normalizedQuery: normalizedQuery, queryTerms: queryTerms)
            if let directHeading = matchedSection, bestHeadingScore >= 35 {
                finalSection = directHeading
            } else {
                finalSection = enclosingSection(forLine: bestLine.lineNumber, in: parsed.sections) ?? matchedSection
            }
        } else if let matchedSection {
            finalSection = matchedSection
            matchedLineNumber = matchedSection.line
            snippet = matchedSection.preview.isEmpty ? matchedSection.title : matchedSection.preview
        } else {
            finalSection = nil
            matchedLineNumber = nil
            snippet = parsed.title
        }

        return MCPSearchHit(
            libraryID: raw.libraryID,
            path: raw.path,
            revision: raw.revision,
            format: .markdown,
            title: parsed.title,
            matchedHeading: finalSection?.title,
            sectionID: finalSection?.sectionID,
            line: matchedLineNumber,
            snippet: snippet,
            score: score
        )
    }

    private static func scoreHTMLDocument(
        raw: MCPRawDocument,
        extracted: MCPHTMLTextExtractor.ExtractedHTML,
        normalizedQuery: String,
        queryTerms: [String]
    ) -> MCPSearchHit? {
        let foldedTitle = foldForSearch(extracted.title)
        let foldedPath = foldForSearch(raw.path)
        let foldedHeadings = extracted.headings.map(foldForSearch)
        let foldedVisibleBody = extracted.visibleLines.map { foldForSearch($0.text) }.joined(separator: "\n")

        let hasExactPhrase = foldedTitle.contains(normalizedQuery)
            || foldedPath.contains(normalizedQuery)
            || foldedHeadings.contains(where: { $0.contains(normalizedQuery) })
            || foldedVisibleBody.contains(normalizedQuery)

        let combinedForTerms = foldedTitle + "\n" + foldedPath + "\n"
            + foldedHeadings.joined(separator: "\n") + "\n" + foldedVisibleBody
        let hasAllTerms = queryTerms.allSatisfy { combinedForTerms.contains($0) }

        guard hasExactPhrase || hasAllTerms else { return nil }

        var score = 0
        if foldedTitle.contains(normalizedQuery) {
            score += 100
        }
        if foldedPath.contains(normalizedQuery) {
            score += 25
        }

        var matchedHeading: String?
        var bestHeadingScore = 0
        for (idx, heading) in extracted.headings.enumerated() {
            let folded = foldedHeadings[idx]
            var hScore = 0
            if folded.contains(normalizedQuery) {
                hScore += 60
            } else if queryTerms.allSatisfy({ folded.contains($0) }) {
                hScore += 35
            }
            if hScore > bestHeadingScore {
                bestHeadingScore = hScore
                matchedHeading = heading
            }
        }
        score += bestHeadingScore

        var bestLine: (lineNumber: Int, text: String)?
        var bestLineScore = 0
        var matchingLineCount = 0

        for line in extracted.visibleLines {
            let foldedLine = foldForSearch(line.text)
            guard !foldedLine.isEmpty else { continue }
            var lineScore = 0
            if foldedLine.contains(normalizedQuery) {
                lineScore += 40
            }
            let termHits = queryTerms.filter { foldedLine.contains($0) }.count
            if termHits > 0 {
                lineScore += termHits * 12
                if termHits == queryTerms.count {
                    lineScore += 15
                }
            }
            if lineScore > 0 {
                matchingLineCount += 1
                if lineScore > bestLineScore {
                    bestLineScore = lineScore
                    bestLine = line
                }
            }
        }

        if foldedVisibleBody.contains(normalizedQuery) {
            score += 30
        }
        score += min(20, matchingLineCount * 2)
        if score == 0 {
            score = 10
        }

        let snippet: String
        let matchedLineNumber: Int?
        if let bestLine {
            matchedLineNumber = bestLine.lineNumber
            snippet = makeSearchSnippet(from: bestLine.text, normalizedQuery: normalizedQuery, queryTerms: queryTerms)
        } else {
            matchedLineNumber = nil
            snippet = extracted.title
        }

        return MCPSearchHit(
            libraryID: raw.libraryID,
            path: raw.path,
            revision: raw.revision,
            format: .html,
            title: extracted.title,
            matchedHeading: matchedHeading,
            sectionID: nil,
            line: matchedLineNumber,
            snippet: snippet,
            score: score
        )
    }

    private static func enclosingSection(
        forLine lineNumber: Int,
        in sections: [MCPOutlineSection]
    ) -> MCPOutlineSection? {
        var best: MCPOutlineSection?
        for section in sections {
            if section.line <= lineNumber && lineNumber <= section.endLine {
                best = section
            } else if section.line > lineNumber {
                break
            }
        }
        return best
    }

    private static func foldForSearch(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func tokenizeForSearch(_ folded: String) -> [String] {
        var tokens: [String] = []
        var seen = Set<String>()
        for part in folded.split(whereSeparator: { $0.isWhitespace }) {
            let token = String(part)
            if !token.isEmpty && seen.insert(token).inserted {
                tokens.append(token)
            }
        }
        return tokens
    }

    private static func makeSearchSnippet(
        from lineText: String,
        normalizedQuery: String,
        queryTerms: [String],
        maxLength: Int = 180
    ) -> String {
        let trimmed = lineText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxLength else { return trimmed }

        let searchOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let anchorIndex = trimmed.range(of: normalizedQuery, options: searchOptions)?.lowerBound
            ?? queryTerms.compactMap { trimmed.range(of: $0, options: searchOptions)?.lowerBound }.min()
            ?? trimmed.startIndex

        let offset = trimmed.distance(from: trimmed.startIndex, to: anchorIndex)
        let startOffset = max(0, offset - (maxLength / 3))
        let startIdx = trimmed.index(trimmed.startIndex, offsetBy: min(startOffset, trimmed.count))
        let endIdx = trimmed.index(startIdx, offsetBy: min(maxLength, trimmed.distance(from: startIdx, to: trimmed.endIndex)))

        var snippet = String(trimmed[startIdx..<endIdx]).trimmingCharacters(in: .whitespaces)
        if startIdx > trimmed.startIndex {
            snippet = "…" + snippet
        }
        if endIdx < trimmed.endIndex {
            snippet += "…"
        }
        return snippet
    }

    // MARK: - Strict Lexical In-Library Link Resolution

    private static func resolveInLibraryLink(
        rawHref: String,
        fromPath sourcePath: String,
        matches lookup: (String) -> [String]
    ) -> (targetPath: String, fragment: String?)? {
        let trimmed = rawHref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else {
            return nil
        }

        // Reject any explicit URL scheme (http:, https:, file:, mailto:, javascript:, data:, etc.)
        let strippedControl = String(trimmed.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        if let url = URL(string: strippedControl), let scheme = url.scheme?.lowercased(), !scheme.isEmpty {
            return nil
        }

        let fragmentParts = trimmed.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let beforeFragment = String(fragmentParts[0])
        let fragment: String?
        if fragmentParts.count > 1 {
            let rawFrag = String(fragmentParts[1])
            let decodedFrag = rawFrag.removingPercentEncoding ?? rawFrag
            fragment = decodedFrag.isEmpty ? nil : decodedFrag
        } else {
            fragment = nil
        }

        let pathWithoutQuery = beforeFragment
            .split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init) ?? beforeFragment
        let decodedPath = pathWithoutQuery.removingPercentEncoding ?? pathWithoutQuery
        guard !decodedPath.isEmpty, !decodedPath.utf8.contains(0), !decodedPath.utf8.starts(with: "//".utf8) else {
            return nil
        }

        let isRootRelative = decodedPath.unicodeScalars.first == "/"
        var stack: [String]
        if isRootRelative {
            stack = []
        } else {
            let sourceDir = (sourcePath as NSString).deletingLastPathComponent
            if sourceDir.isEmpty || sourceDir == "." {
                stack = []
            } else {
                stack = sourceDir.unicodeScalars.split(separator: "/").map(String.init)
            }
        }

        for segmentSub in decodedPath.unicodeScalars.split(separator: "/") {
            let segment = String(segmentSub)
            if segment == "." {
                continue
            }
            if segment == ".." {
                // Reject any link attempting to traverse above the library root.
                if stack.isEmpty {
                    return nil
                }
                stack.removeLast()
            } else {
                stack.append(segment)
            }
        }

        guard !stack.isEmpty else { return nil }

        // Expand only the leaf, after strict lexical containment checks. Never
        // ask Foundation to resolve or probe a link supplied by a document.
        let leaf = URL(fileURLWithPath: "/" + stack.removeLast(), isDirectory: false)
        var candidates = LibraryFileSystem.markdownLinkCandidates(for: leaf)
        if leaf.pathExtension.isEmpty {
            // The reader's preferred candidates can be a subset of the formats
            // in the authorized inventory. Include the rest before testing uniqueness.
            let remaining = DocumentFormat.markdownExtensions.subtracting(candidates.map(\.pathExtension))
            candidates += remaining.map { leaf.appendingPathExtension($0) }
        }
        let matches = candidates.flatMap { lookup((stack + [$0.lastPathComponent]).joined(separator: "/")) }
        guard matches.count == 1, let target = matches.first, target != sourcePath else { return nil }
        return (target, fragment)
    }
}
