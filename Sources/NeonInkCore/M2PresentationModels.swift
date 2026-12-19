import Foundation

// MARK: - Keyboard Navigation Helpers

public enum M2KeyboardNavigation {
    /// Moves a zero-based selection index by `delta` with wrap-around when `count > 0`.
    /// Returns `0` when `count <= 0`.
    public static func movedIndex(current: Int, delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let normalizedCurrent = ((current % count) + count) % count
        return (normalizedCurrent + (delta % count) + count) % count
    }

    /// Clamps a zero-based selection index into `0..<count`, or returns `nil` when `count <= 0`.
    public static func clampedIndex(_ index: Int, count: Int) -> Int? {
        guard count > 0 else { return nil }
        return min(max(0, index), count - 1)
    }
}

// MARK: - Full-Text Search Presentation

public enum FullTextSearchScope: Hashable, Codable, Sendable {
    case allLibraries
    case library(UUID)

    public var libraryID: UUID? {
        switch self {
        case .allLibraries: return nil
        case .library(let id): return id
        }
    }
}

public struct SearchLibraryOption: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let displayName: String
    public let isOffline: Bool

    public init(id: UUID, displayName: String, isOffline: Bool = false) {
        self.id = id
        self.displayName = displayName
        self.isOffline = isOffline
    }

    public init(library: LibraryRecord, isOffline: Bool = false) {
        self.id = library.id
        self.displayName = library.displayName
        self.isOffline = isOffline
    }
}

public struct SearchSnippetHighlight: Hashable, Codable, Sendable {
    /// UTF-16 start offset into `SearchResultRowItem.snippet`.
    public let location: Int
    /// UTF-16 length into `SearchResultRowItem.snippet`.
    public let length: Int

    public init(location: Int, length: Int) {
        self.location = max(0, location)
        self.length = max(0, length)
    }
}

public struct SearchSnippetSegment: Equatable, Hashable, Sendable {
    public let text: String
    public let isHighlighted: Bool

    public init(text: String, isHighlighted: Bool) {
        self.text = text
        self.isHighlighted = isHighlighted
    }
}

public struct SearchResultRowItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let documentID: DocumentID
    public let title: String
    public let fileName: String
    public let relativePath: String
    public let libraryName: String
    public let format: DocumentFormat
    public let matchedHeading: String?
    public let matchedHeadingSlug: String?
    public let snippet: String
    public let highlights: [SearchSnippetHighlight]
    public let matchCount: Int
    public let isDuplicateFileName: Bool
    public let modifiedAt: Date?

    public init(
        id: String? = nil,
        documentID: DocumentID,
        title: String,
        fileName: String? = nil,
        relativePath: String? = nil,
        libraryName: String,
        format: DocumentFormat? = nil,
        matchedHeading: String? = nil,
        matchedHeadingSlug: String? = nil,
        snippet: String = "",
        highlights: [SearchSnippetHighlight] = [],
        matchCount: Int = 1,
        isDuplicateFileName: Bool = false,
        modifiedAt: Date? = nil
    ) {
        let resolvedRelativePath = relativePath ?? documentID.relativePath
        let resolvedFileName = fileName ?? documentID.fileName
        let resolvedFormat = format ?? documentID.format

        self.id = id ?? "\(documentID.libraryID.uuidString)::\(resolvedRelativePath)::\(matchedHeadingSlug ?? "")"
        self.documentID = documentID
        self.title = title
        self.fileName = resolvedFileName
        self.relativePath = resolvedRelativePath
        self.libraryName = libraryName
        self.format = resolvedFormat
        self.matchedHeading = matchedHeading
        self.matchedHeadingSlug = matchedHeadingSlug
        self.snippet = snippet
        self.highlights = highlights
        self.matchCount = max(1, matchCount)
        self.isDuplicateFileName = isDuplicateFileName
        self.modifiedAt = modifiedAt
    }

    /// Splits `snippet` into non-overlapping plain and highlighted segments.
    /// Out-of-bounds, unsorted, or overlapping UTF-16 ranges are safely clamped and merged.
    public func snippetSegments() -> [SearchSnippetSegment] {
        guard !snippet.isEmpty else { return [] }
        guard !highlights.isEmpty else {
            return [SearchSnippetSegment(text: snippet, isHighlighted: false)]
        }

        let utf16 = snippet.utf16
        let totalUTF16Length = utf16.count

        // Clamp UTF-16 spans and discard empty spans
        var clampedSpans: [(start: Int, end: Int)] = []
        clampedSpans.reserveCapacity(highlights.count)

        for highlight in highlights {
            let start = min(max(0, highlight.location), totalUTF16Length)
            let end = min(max(start, highlight.location + highlight.length), totalUTF16Length)
            if end > start {
                clampedSpans.append((start: start, end: end))
            }
        }

        guard !clampedSpans.isEmpty else {
            return [SearchSnippetSegment(text: snippet, isHighlighted: false)]
        }

        clampedSpans.sort { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            return lhs.end < rhs.end
        }

        // Merge overlapping or adjacent highlight spans
        var merged: [(start: Int, end: Int)] = []
        for span in clampedSpans {
            if let last = merged.last, span.start <= last.end {
                merged[merged.count - 1].end = max(last.end, span.end)
            } else {
                merged.append(span)
            }
        }

        // Convert UTF-16 offsets to safe String.Index boundaries
        var segments: [SearchSnippetSegment] = []
        var cursor = snippet.startIndex

        for span in merged {
            let rawStart = utf16.index(utf16.startIndex, offsetBy: span.start)
            let rawEnd = utf16.index(utf16.startIndex, offsetBy: span.end)
            let startIndex = String.Index(rawStart, within: snippet) ?? snippet.index(before: snippet.index(after: cursor))
            let endIndex = String.Index(rawEnd, within: snippet) ?? snippet.endIndex

            let clampedStart = max(cursor, startIndex)
            let clampedEnd = max(clampedStart, endIndex)

            if clampedStart > cursor {
                segments.append(
                    SearchSnippetSegment(
                        text: String(snippet[cursor..<clampedStart]),
                        isHighlighted: false
                    )
                )
            }
            if clampedEnd > clampedStart {
                segments.append(
                    SearchSnippetSegment(
                        text: String(snippet[clampedStart..<clampedEnd]),
                        isHighlighted: true
                    )
                )
            }
            cursor = clampedEnd
        }

        if cursor < snippet.endIndex {
            segments.append(
                SearchSnippetSegment(
                    text: String(snippet[cursor..<snippet.endIndex]),
                    isHighlighted: false
                )
            )
        }

        return segments
    }
}

public enum FullTextSearchState: Equatable, Sendable {
    case idle
    case searching
    case indexing(progress: Double?, message: String?)
    case results([SearchResultRowItem])
    case error(String)

    public var results: [SearchResultRowItem] {
        switch self {
        case .results(let items): return items
        case .idle, .searching, .indexing, .error: return []
        }
    }
}

public enum FullTextSearchEmptyStateKind: Equatable, Sendable {
    case noLibraries
    case idle
    case indexing(progress: Double?, message: String?)
    case searching
    case noMatches(canBroadenToAllLibraries: Bool)
    case error(String)
}

public enum FullTextSearchPresentation {
    public static func resolvedScope(
        _ scope: FullTextSearchScope,
        availableLibraries: [SearchLibraryOption]
    ) -> FullTextSearchScope {
        switch scope {
        case .allLibraries:
            return .allLibraries
        case .library(let id):
            if availableLibraries.contains(where: { $0.id == id }) {
                return .library(id)
            }
            return .allLibraries
        }
    }

    public static func emptyState(
        query: String,
        scope: FullTextSearchScope,
        libraries: [SearchLibraryOption],
        state: FullTextSearchState
    ) -> FullTextSearchEmptyStateKind? {
        if libraries.isEmpty {
            return .noLibraries
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)

        switch state {
        case .idle:
            return .idle
        case .indexing(let progress, let message):
            return .indexing(progress: progress, message: message)
        case .searching:
            return .searching
        case .error(let message):
            return .error(message)
        case .results(let items):
            if trimmed.isEmpty && items.isEmpty {
                return .idle
            }
            if items.isEmpty {
                let effectiveScope = resolvedScope(scope, availableLibraries: libraries)
                let canBroaden = effectiveScope.libraryID != nil && libraries.count > 1
                return .noMatches(canBroadenToAllLibraries: canBroaden)
            }
            return nil
        }
    }

    public static func duplicateFileNames(in results: [SearchResultRowItem]) -> Set<String> {
        var counts: [String: Int] = [:]
        for item in results {
            counts[item.fileName.lowercased(), default: 0] += 1
        }
        return Set(counts.filter { $0.value > 1 }.keys)
    }
}

// MARK: - Backlinks Presentation

public struct BacklinkRowItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let sourceDocumentID: DocumentID
    public let sourceTitle: String
    public let sourceFileName: String
    public let sourceRelativePath: String
    public let libraryName: String
    public let sourceFormat: DocumentFormat
    public let linkText: String?
    public let contextSnippet: String?
    public let sourceHeading: String?
    public let sourceHeadingSlug: String?
    public let occurrenceCount: Int
    public let isCrossLibrary: Bool
    public let isDuplicateFileName: Bool

    public init(
        id: String? = nil,
        sourceDocumentID: DocumentID,
        sourceTitle: String,
        sourceFileName: String? = nil,
        sourceRelativePath: String? = nil,
        libraryName: String,
        sourceFormat: DocumentFormat? = nil,
        linkText: String? = nil,
        contextSnippet: String? = nil,
        sourceHeading: String? = nil,
        sourceHeadingSlug: String? = nil,
        occurrenceCount: Int = 1,
        isCrossLibrary: Bool = false,
        isDuplicateFileName: Bool = false
    ) {
        let resolvedRelativePath = sourceRelativePath ?? sourceDocumentID.relativePath
        let resolvedFileName = sourceFileName ?? sourceDocumentID.fileName
        let resolvedFormat = sourceFormat ?? sourceDocumentID.format

        self.id = id ?? "\(sourceDocumentID.libraryID.uuidString)::\(resolvedRelativePath)::\(sourceHeadingSlug ?? "")::\(linkText ?? "")"
        self.sourceDocumentID = sourceDocumentID
        self.sourceTitle = sourceTitle
        self.sourceFileName = resolvedFileName
        self.sourceRelativePath = resolvedRelativePath
        self.libraryName = libraryName
        self.sourceFormat = resolvedFormat
        self.linkText = linkText
        self.contextSnippet = contextSnippet
        self.sourceHeading = sourceHeading
        self.sourceHeadingSlug = sourceHeadingSlug
        self.occurrenceCount = max(1, occurrenceCount)
        self.isCrossLibrary = isCrossLibrary
        self.isDuplicateFileName = isDuplicateFileName
    }
}

public struct BacklinkSourceGroup: Identifiable, Hashable, Sendable {
    public var id: DocumentID { sourceDocumentID }
    public let sourceDocumentID: DocumentID
    public let sourceTitle: String
    public let sourceFileName: String
    public let sourceRelativePath: String
    public let libraryName: String
    public let sourceFormat: DocumentFormat
    public let isCrossLibrary: Bool
    public let isDuplicateFileName: Bool
    public let mentions: [BacklinkRowItem]
    public let totalOccurrences: Int

    public init(
        sourceDocumentID: DocumentID,
        sourceTitle: String,
        sourceFileName: String,
        sourceRelativePath: String,
        libraryName: String,
        sourceFormat: DocumentFormat,
        isCrossLibrary: Bool,
        isDuplicateFileName: Bool,
        mentions: [BacklinkRowItem]
    ) {
        self.sourceDocumentID = sourceDocumentID
        self.sourceTitle = sourceTitle
        self.sourceFileName = sourceFileName
        self.sourceRelativePath = sourceRelativePath
        self.libraryName = libraryName
        self.sourceFormat = sourceFormat
        self.isCrossLibrary = isCrossLibrary
        self.isDuplicateFileName = isDuplicateFileName
        self.mentions = mentions
        self.totalOccurrences = mentions.reduce(0) { $0 + $1.occurrenceCount }
    }
}

public enum BacklinksPanelState: Equatable, Sendable {
    case noDocumentSelected
    case loading
    case loaded([BacklinkRowItem])
    case unavailable(String)

    public var items: [BacklinkRowItem] {
        switch self {
        case .loaded(let rows): return rows
        case .noDocumentSelected, .loading, .unavailable: return []
        }
    }
}

public enum BacklinksPresentation {
    public static func filter(_ items: [BacklinkRowItem], query: String) -> [BacklinkRowItem] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return items }
        return items.filter { item in
            item.sourceTitle.lowercased().contains(needle)
                || item.sourceFileName.lowercased().contains(needle)
                || item.sourceRelativePath.lowercased().contains(needle)
                || item.libraryName.lowercased().contains(needle)
                || (item.linkText?.lowercased().contains(needle) ?? false)
                || (item.sourceHeading?.lowercased().contains(needle) ?? false)
                || (item.contextSnippet?.lowercased().contains(needle) ?? false)
        }
    }

    public static func groupedSources(from items: [BacklinkRowItem]) -> [BacklinkSourceGroup] {
        var order: [DocumentID] = []
        var grouped: [DocumentID: [BacklinkRowItem]] = [:]

        for item in items {
            if grouped[item.sourceDocumentID] == nil {
                order.append(item.sourceDocumentID)
            }
            grouped[item.sourceDocumentID, default: []].append(item)
        }

        var fileNameCounts: [String: Int] = [:]
        for docID in order {
            if let first = grouped[docID]?.first {
                fileNameCounts[first.sourceFileName.lowercased(), default: 0] += 1
            }
        }

        return order.compactMap { docID in
            guard let mentions = grouped[docID], let first = mentions.first else { return nil }
            let hasDuplicateName = first.isDuplicateFileName
                || (fileNameCounts[first.sourceFileName.lowercased()] ?? 0) > 1
            return BacklinkSourceGroup(
                sourceDocumentID: docID,
                sourceTitle: first.sourceTitle,
                sourceFileName: first.sourceFileName,
                sourceRelativePath: first.sourceRelativePath,
                libraryName: first.libraryName,
                sourceFormat: first.sourceFormat,
                isCrossLibrary: mentions.contains(where: \.isCrossLibrary),
                isDuplicateFileName: hasDuplicateName,
                mentions: mentions
            )
        }
    }
}

// MARK: - Library Exclusions Editor Presentation

public enum LibraryExclusionValidationError: Error, Equatable, Sendable, LocalizedError {
    case empty
    case absolutePathNotAllowed(String)
    case parentTraversalNotAllowed(String)
    case duplicate(String)

    public var errorDescription: String? {
        switch self {
        case .empty:
            return "Enter a folder name, relative path, or pattern to exclude."
        case .absolutePathNotAllowed(let pattern):
            return "“\(pattern)” is an absolute path. Use a folder name or library-relative path instead."
        case .parentTraversalNotAllowed(let pattern):
            return "“\(pattern)” cannot contain parent directory traversal (..)."
        case .duplicate(let pattern):
            return "“\(pattern)” is already in the exclusions list."
        }
    }
}

public struct LibraryExclusionsDraft: Equatable, Sendable {
    public private(set) var patterns: [String]
    public let defaultPatterns: [String]

    public init(
        patterns: [String],
        defaultPatterns: [String] = LibraryRecord.defaultExclusions
    ) {
        self.defaultPatterns = defaultPatterns
        var seen: Set<String> = []
        var cleaned: [String] = []
        for raw in patterns {
            let normalized = Self.normalizePattern(raw)
            guard !normalized.isEmpty, !seen.contains(normalized) else { continue }
            seen.insert(normalized)
            cleaned.append(normalized)
        }
        self.patterns = cleaned
    }

    public var defaultPatternSet: Set<String> {
        Set(defaultPatterns)
    }

    public var customPatterns: [String] {
        let defaults = defaultPatternSet
        return patterns.filter { !defaults.contains($0) }
    }

    public var activeDefaultPatterns: [String] {
        let defaults = defaultPatternSet
        return patterns.filter { defaults.contains($0) }
    }

    public var missingDefaultPatterns: [String] {
        let current = Set(patterns)
        return defaultPatterns.filter { !current.contains($0) }
    }

    public var matchesDefaults: Bool {
        patterns == defaultPatterns
    }

    public func hasChanges(comparedTo original: [String]) -> Bool {
        let normalizedOriginal = LibraryExclusionsDraft(
            patterns: original,
            defaultPatterns: defaultPatterns
        ).patterns
        return patterns != normalizedOriginal
    }

    public static func normalizePattern(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasPrefix("./") {
            value.removeFirst(2)
        }
        while value.count > 1 && value.hasSuffix("/") {
            value.removeLast()
        }
        return value
    }

    public func validateAddition(_ raw: String) -> Result<String, LibraryExclusionValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.empty)
        }
        if trimmed.hasPrefix("/") {
            return .failure(.absolutePathNotAllowed(trimmed))
        }

        let normalized = Self.normalizePattern(trimmed)
        guard !normalized.isEmpty, normalized != "." else {
            return .failure(.empty)
        }

        let components = normalized.split(separator: "/", omittingEmptySubsequences: false)
        if components.contains("..") {
            return .failure(.parentTraversalNotAllowed(normalized))
        }

        if patterns.contains(normalized) {
            return .failure(.duplicate(normalized))
        }

        return .success(normalized)
    }

    @discardableResult
    public mutating func addPattern(_ raw: String) -> Result<String, LibraryExclusionValidationError> {
        let validation = validateAddition(raw)
        if case .success(let normalized) = validation {
            patterns.append(normalized)
        }
        return validation
    }

    @discardableResult
    public mutating func addPatterns(
        fromBatchInput raw: String
    ) -> (added: [String], errors: [LibraryExclusionValidationError]) {
        let tokens = raw
            .components(separatedBy: CharacterSet(charactersIn: ",\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !tokens.isEmpty else {
            return (added: [], errors: [.empty])
        }

        var added: [String] = []
        var errors: [LibraryExclusionValidationError] = []

        for token in tokens {
            switch addPattern(token) {
            case .success(let normalized):
                added.append(normalized)
            case .failure(let error):
                errors.append(error)
            }
        }
        return (added: added, errors: errors)
    }

    public mutating func removePattern(_ pattern: String) {
        patterns.removeAll { $0 == pattern }
    }

    public mutating func restoreMissingDefaults() {
        let current = Set(patterns)
        let missing = defaultPatterns.filter { !current.contains($0) }
        patterns.insert(contentsOf: missing, at: 0)
    }

    public mutating func resetToDefaults() {
        patterns = defaultPatterns
    }

    public func availableSuggestions(from folderPaths: [String]) -> [String] {
        let existing = Set(patterns)
        var seen: Set<String> = []
        var result: [String] = []
        for rawPath in folderPaths {
            let normalized = Self.normalizePattern(rawPath)
            guard !normalized.isEmpty,
                  !normalized.hasPrefix("/"),
                  !normalized.split(separator: "/").contains(".."),
                  !existing.contains(normalized),
                  !seen.contains(normalized) else {
                continue
            }
            seen.insert(normalized)
            result.append(normalized)
        }
        return result
    }
}

// MARK: - Review Inbox Presentation

public enum ReviewInboxStatus: String, Codable, Hashable, Sendable {
    case unread
    case reviewed

    public var displayName: String {
        switch self {
        case .unread: return "Unread"
        case .reviewed: return "Reviewed"
        }
    }
}

public enum ReviewInboxChangeKind: Hashable, Codable, Sendable {
    case added
    case modified
    case renamed(previousRelativePath: String?)
    case deleted

    public var badgeLabel: String {
        switch self {
        case .added: return "New"
        case .modified: return "Changed"
        case .renamed: return "Renamed"
        case .deleted: return "Removed"
        }
    }

    public var systemImage: String {
        switch self {
        case .added: return "plus.circle.fill"
        case .modified: return "pencil.circle.fill"
        case .renamed: return "arrow.right.circle.fill"
        case .deleted: return "minus.circle.fill"
        }
    }
}

public enum ReviewInboxFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case unread
    case reviewed
    case all

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .unread: return "Unread"
        case .reviewed: return "Reviewed"
        case .all: return "All"
        }
    }
}

public struct ReviewInboxRowItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let documentID: DocumentID
    public let title: String
    public let fileName: String
    public let relativePath: String
    public let libraryName: String
    public let format: DocumentFormat
    public let status: ReviewInboxStatus
    /// Tracks whether the current revision has been opened in the reader,
    /// kept strictly separate from explicit `status == .reviewed`.
    public let hasOpenedCurrentRevision: Bool
    public let changeKind: ReviewInboxChangeKind
    public let revisionLabel: String?
    public let changeSummary: String?
    public let detectedAt: Date?
    public let reviewedAt: Date?
    public let isDuplicateFileName: Bool

    public init(
        id: String? = nil,
        documentID: DocumentID,
        title: String,
        fileName: String? = nil,
        relativePath: String? = nil,
        libraryName: String,
        format: DocumentFormat? = nil,
        status: ReviewInboxStatus,
        hasOpenedCurrentRevision: Bool = false,
        changeKind: ReviewInboxChangeKind = .modified,
        revisionLabel: String? = nil,
        changeSummary: String? = nil,
        detectedAt: Date? = nil,
        reviewedAt: Date? = nil,
        isDuplicateFileName: Bool = false
    ) {
        let resolvedRelativePath = relativePath ?? documentID.relativePath
        let resolvedFileName = fileName ?? documentID.fileName
        let resolvedFormat = format ?? documentID.format

        self.id = id ?? "\(documentID.libraryID.uuidString)::\(resolvedRelativePath)::\(revisionLabel ?? "current")"
        self.documentID = documentID
        self.title = title
        self.fileName = resolvedFileName
        self.relativePath = resolvedRelativePath
        self.libraryName = libraryName
        self.format = resolvedFormat
        self.status = status
        self.hasOpenedCurrentRevision = hasOpenedCurrentRevision
        self.changeKind = changeKind
        self.revisionLabel = revisionLabel
        self.changeSummary = changeSummary
        self.detectedAt = detectedAt
        self.reviewedAt = reviewedAt
        self.isDuplicateFileName = isDuplicateFileName
    }

    public var canOpenDocument: Bool {
        changeKind != .deleted
    }
}

public struct ReviewInboxCounts: Equatable, Sendable {
    public let unread: Int
    public let reviewed: Int
    public var total: Int { unread + reviewed }

    public init(unread: Int, reviewed: Int) {
        self.unread = max(0, unread)
        self.reviewed = max(0, reviewed)
    }
}

public enum ReviewInboxEmptyStateKind: Equatable, Sendable {
    case noLibraries
    case awaitingBaseline
    case allCaughtUp(reviewedCount: Int)
    case noReviewedItems(unreadCount: Int)
    case emptyInbox
}

public enum ReviewInboxPresentation {
    public static func counts(
        for entries: [ReviewInboxRowItem],
        scopeLibraryID: UUID? = nil
    ) -> ReviewInboxCounts {
        let scoped = scopeLibraryID.map { libID in
            entries.filter { $0.documentID.libraryID == libID }
        } ?? entries

        var unreadCount = 0
        var reviewedCount = 0
        for entry in scoped {
            switch entry.status {
            case .unread: unreadCount += 1
            case .reviewed: reviewedCount += 1
            }
        }
        return ReviewInboxCounts(unread: unreadCount, reviewed: reviewedCount)
    }

    public static func filteredEntries(
        _ entries: [ReviewInboxRowItem],
        filter: ReviewInboxFilter,
        scopeLibraryID: UUID? = nil
    ) -> [ReviewInboxRowItem] {
        entries.filter { entry in
            if let scopeLibraryID, entry.documentID.libraryID != scopeLibraryID {
                return false
            }
            switch filter {
            case .unread:
                return entry.status == .unread
            case .reviewed:
                return entry.status == .reviewed
            case .all:
                return true
            }
        }
    }

    public static func duplicateFileNames(in entries: [ReviewInboxRowItem]) -> Set<String> {
        var counts: [String: Int] = [:]
        for entry in entries {
            counts[entry.fileName.lowercased(), default: 0] += 1
        }
        return Set(counts.filter { $0.value > 1 }.keys)
    }

    public static func emptyState(
        hasConnectedLibraries: Bool,
        baselineEstablished: Bool,
        allEntries: [ReviewInboxRowItem],
        visibleEntries: [ReviewInboxRowItem],
        filter: ReviewInboxFilter,
        scopeLibraryID: UUID? = nil
    ) -> ReviewInboxEmptyStateKind? {
        if !hasConnectedLibraries {
            return .noLibraries
        }
        guard visibleEntries.isEmpty else {
            return nil
        }

        let summary = counts(for: allEntries, scopeLibraryID: scopeLibraryID)
        if !baselineEstablished && summary.total == 0 {
            return .awaitingBaseline
        }

        switch filter {
        case .unread:
            return summary.total == 0 ? .emptyInbox : .allCaughtUp(reviewedCount: summary.reviewed)
        case .reviewed:
            return summary.unread > 0 ? .noReviewedItems(unreadCount: summary.unread) : .emptyInbox
        case .all:
            return .emptyInbox
        }
    }
}
