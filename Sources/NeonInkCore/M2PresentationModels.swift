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
    public let tagReason: String?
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
        tagReason: String? = nil,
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
        self.tagReason = tagReason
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

/// References in each stored excerpt array share one raw destination, in source order.
/// Keep their labels together so adjacent links coalesced by TextKit can be split.
public struct BacklinkOccurrence: Hashable, Sendable {
    let reference: IndexedLinkReference
    public let revision: String
    public let href: String
    public let index: Int
    public let labels: [String?]

    public func hash(into hasher: inout Hasher) {
        // Avoid hashing the same shared label array for every row.
        hasher.combine(reference.order)
        hasher.combine(revision)
    }
}

public struct BacklinkRowItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let sourceDocumentID: DocumentID
    public let sourceTitle: String
    public let sourceFileName: String
    public let sourceRelativePath: String
    public let libraryName: String
    public let sourceFormat: DocumentFormat
    public let linkText: String?
    public let linkOffset: Int?
    public internal(set) var occurrence: BacklinkOccurrence?
    public internal(set) var repetition: String?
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
        linkOffset: Int? = nil,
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
        self.linkOffset = linkOffset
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

    /// Evaluates whether a library-relative path would be excluded by the draft patterns
    /// using the shared `LibraryFileSystem.isPathExcluded` rules.
    public func excludes(relativePath: String) -> Bool {
        LibraryFileSystem.isPathExcluded(relativePath: relativePath, exclusions: patterns)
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

public enum ReviewInboxReadState: String, Codable, Hashable, Sendable {
    case unread
    case read

    public var displayName: String {
        switch self {
        case .unread: return "Unread"
        case .read: return "Read"
        }
    }
}

public enum ReviewInboxReviewState: String, Codable, Hashable, Sendable {
    case needsReview
    case reviewed

    public var displayName: String {
        switch self {
        case .needsReview: return "Needs Review"
        case .reviewed: return "Reviewed"
        }
    }
}

/// Independent per-revision reading and inbox-review state.
///
/// Opening a document marks the current revision read without marking it reviewed.
/// Explicitly marking a revision reviewed clears it from Needs Review without implying
/// formal human approval and without altering reading history. Reopening review keeps
/// reading history intact. A later revision becomes both unread and needs review while
/// preserving prior revision history.
public struct ReviewInboxRevisionState: Codable, Equatable, Hashable, Sendable {
    public let currentRevisionID: String
    public let lastReadRevisionID: String?
    public let lastReviewedRevisionID: String?
    public let lastReadAt: Date?
    public let lastReviewedAt: Date?

    public init(
        currentRevisionID: String,
        lastReadRevisionID: String? = nil,
        lastReviewedRevisionID: String? = nil,
        lastReadAt: Date? = nil,
        lastReviewedAt: Date? = nil
    ) {
        self.currentRevisionID = currentRevisionID
        self.lastReadRevisionID = lastReadRevisionID
        self.lastReviewedRevisionID = lastReviewedRevisionID
        self.lastReadAt = lastReadAt
        self.lastReviewedAt = lastReviewedAt
    }

    public init(
        currentRevisionID: String,
        readState: ReviewInboxReadState,
        reviewState: ReviewInboxReviewState,
        lastReadAt: Date? = nil,
        lastReviewedAt: Date? = nil
    ) {
        self.init(
            currentRevisionID: currentRevisionID,
            lastReadRevisionID: readState == .read ? currentRevisionID : nil,
            lastReviewedRevisionID: reviewState == .reviewed ? currentRevisionID : nil,
            lastReadAt: lastReadAt,
            lastReviewedAt: lastReviewedAt
        )
    }

    public var readState: ReviewInboxReadState {
        lastReadRevisionID == currentRevisionID ? .read : .unread
    }

    public var reviewState: ReviewInboxReviewState {
        lastReviewedRevisionID == currentRevisionID ? .reviewed : .needsReview
    }

    public var isUnread: Bool {
        readState == .unread
    }

    public var isRead: Bool {
        readState == .read
    }

    public var needsReview: Bool {
        reviewState == .needsReview
    }

    public var isReviewed: Bool {
        reviewState == .reviewed
    }

    /// True when the user opened/read this revision, and it still awaits an explicit review action.
    public var isReadPendingReview: Bool {
        readState == .read && reviewState == .needsReview
    }

    /// True when this revision has never been opened and still awaits an explicit review action.
    public var isUnreadPendingReview: Bool {
        readState == .unread && reviewState == .needsReview
    }

    /// True when an earlier revision was reviewed and a newer revision has arrived since.
    public var hasUpdatedSinceLastReview: Bool {
        guard let lastReviewedRevisionID else { return false }
        return lastReviewedRevisionID != currentRevisionID
    }

    /// True when an earlier revision was read and a newer revision has arrived since.
    public var hasUpdatedSinceLastRead: Bool {
        guard let lastReadRevisionID else { return false }
        return lastReadRevisionID != currentRevisionID
    }

    /// Marks the current revision as read without changing review state.
    public func markingCurrentRevisionRead(at date: Date? = nil) -> ReviewInboxRevisionState {
        ReviewInboxRevisionState(
            currentRevisionID: currentRevisionID,
            lastReadRevisionID: currentRevisionID,
            lastReviewedRevisionID: lastReviewedRevisionID,
            lastReadAt: date ?? lastReadAt,
            lastReviewedAt: lastReviewedAt
        )
    }

    /// Explicitly marks the current revision as reviewed in the inbox without altering
    /// reading history and without implying formal human approval.
    public func markingCurrentRevisionReviewed(at date: Date? = nil) -> ReviewInboxRevisionState {
        ReviewInboxRevisionState(
            currentRevisionID: currentRevisionID,
            lastReadRevisionID: lastReadRevisionID,
            lastReviewedRevisionID: currentRevisionID,
            lastReadAt: lastReadAt,
            lastReviewedAt: date ?? lastReviewedAt
        )
    }

    /// Reopens review for the current revision while preserving reading history (`lastReadRevisionID` and `lastReadAt`).
    public func reopeningCurrentRevisionReview() -> ReviewInboxRevisionState {
        let updatedReviewedRevisionID = (lastReviewedRevisionID == currentRevisionID) ? nil : lastReviewedRevisionID
        let updatedReviewedAt = (lastReviewedRevisionID == currentRevisionID) ? nil : lastReviewedAt
        return ReviewInboxRevisionState(
            currentRevisionID: currentRevisionID,
            lastReadRevisionID: lastReadRevisionID,
            lastReviewedRevisionID: updatedReviewedRevisionID,
            lastReadAt: lastReadAt,
            lastReviewedAt: updatedReviewedAt
        )
    }

    /// Advances to a later revision while retaining prior read/review history.
    /// If `newRevisionID` differs from prior read/reviewed revisions, the new revision
    /// is automatically `.unread` and `.needsReview`.
    public func advancing(toRevision newRevisionID: String) -> ReviewInboxRevisionState {
        ReviewInboxRevisionState(
            currentRevisionID: newRevisionID,
            lastReadRevisionID: lastReadRevisionID,
            lastReviewedRevisionID: lastReviewedRevisionID,
            lastReadAt: lastReadAt,
            lastReviewedAt: lastReviewedAt
        )
    }
}

// MARK: - Inbox Conversation Actions

/// Safe, explicit user-triggered conversation action derived exclusively from a
/// validated `ReviewSessionReference`.
///
/// Only canonical Codex links (`.codexURL`), validated Claude Code resume commands
/// (`.claudeResumeCommand`, copy-only), or validated safe session identifiers are surfaced.
/// Arbitrary URLs or commands can never be constructed directly.
public enum ReviewInboxConversationActionKind: Equatable, Hashable, Sendable {
    /// Open a validated Codex deep link on explicit user click (never auto-launched).
    case openInCodex(url: URL)
    /// Copy a validated Claude Code resume command to the clipboard (copy only, never execute).
    case copyClaudeResumeCommand(command: String)
    /// Copy a validated session identifier to the clipboard.
    case copySessionID(sessionID: String)
}

public struct ReviewInboxConversationAction: Equatable, Hashable, Sendable {
    public let kind: ReviewInboxConversationActionKind
    /// Self-reported provider label from `ReviewSessionReference` for context only; never implies verification.
    public let providerLabel: String?
    /// Validated session ID from `ReviewSessionReference` for secondary copy actions; never rendered verbatim in the main row.
    public let safeSessionID: String?

    private init(
        kind: ReviewInboxConversationActionKind,
        providerLabel: String?,
        safeSessionID: String?
    ) {
        self.kind = kind
        self.providerLabel = providerLabel
        self.safeSessionID = safeSessionID
    }

    /// Factory method resolving a safe presentation action exclusively from a validated
    /// `ReviewSessionReference`. Returns `nil` when no canonical Codex link, validated
    /// Claude Code resume command, or safe session identifier is available.
    public static func resolve(from session: ReviewSessionReference?) -> ReviewInboxConversationAction? {
        guard let session, !session.isEmpty else { return nil }
        let providerLabel = session.provider
        let safeID = session.id

        if let codexURL = session.codexURL {
            return ReviewInboxConversationAction(
                kind: .openInCodex(url: codexURL),
                providerLabel: providerLabel,
                safeSessionID: safeID
            )
        }

        if let resumeCommand = session.claudeResumeCommand {
            return ReviewInboxConversationAction(
                kind: .copyClaudeResumeCommand(command: resumeCommand),
                providerLabel: providerLabel,
                safeSessionID: safeID
            )
        }

        if let safeID {
            return ReviewInboxConversationAction(
                kind: .copySessionID(sessionID: safeID),
                providerLabel: providerLabel,
                safeSessionID: safeID
            )
        }

        return nil
    }

    public var primaryTitle: String {
        switch kind {
        case .openInCodex:
            return "Open in Codex"
        case .copyClaudeResumeCommand:
            return "Copy Resume Command"
        case .copySessionID:
            return "Copy Session ID"
        }
    }

    public var primarySystemImage: String {
        switch kind {
        case .openInCodex:
            return "arrow.up.forward.app"
        case .copyClaudeResumeCommand, .copySessionID:
            return "doc.on.doc"
        }
    }

    /// Fallback button title when Codex is not installed / unable to handle the link on this Mac.
    public var unavailableFallbackTitle: String? {
        switch kind {
        case .openInCodex:
            return "Copy Codex Link"
        case .copyClaudeResumeCommand, .copySessionID:
            return nil
        }
    }

    /// Fallback clipboard payload when Codex is unavailable (validated Codex link only, never arbitrary URLs).
    public var unavailableFallbackCopyValue: String? {
        switch kind {
        case .openInCodex(let url):
            return url.absoluteString
        case .copyClaudeResumeCommand, .copySessionID:
            return nil
        }
    }

    /// Direct clipboard value for copy-based actions (nil for `.openInCodex`, which prefers opening first).
    public var directCopyValue: String? {
        switch kind {
        case .openInCodex:
            return nil
        case .copyClaudeResumeCommand(let command):
            return command
        case .copySessionID(let sessionID):
            return sessionID
        }
    }

    public var primaryHelpText: String {
        switch kind {
        case .openInCodex:
            return "Open the self-reported Codex conversation link"
        case .copyClaudeResumeCommand:
            return "Copy the Claude Code resume command to the clipboard (never runs automatically)"
        case .copySessionID:
            if let providerLabel {
                return "Copy the self-reported \(providerLabel) session ID to the clipboard"
            }
            return "Copy the self-reported session ID to the clipboard"
        }
    }

    public var unavailableHelpText: String? {
        switch kind {
        case .openInCodex:
            return "Codex is unavailable on this Mac. Copy the validated Codex link to the clipboard instead."
        case .copyClaudeResumeCommand, .copySessionID:
            return nil
        }
    }

    public var primaryAccessibilityLabel: String {
        switch kind {
        case .openInCodex:
            return "Open in Codex"
        case .copyClaudeResumeCommand:
            return "Copy Claude Code resume command"
        case .copySessionID:
            if let providerLabel {
                return "Copy \(providerLabel) session ID"
            }
            return "Copy session ID"
        }
    }

    public var unavailableAccessibilityLabel: String? {
        switch kind {
        case .openInCodex:
            return "Copy Codex link"
        case .copyClaudeResumeCommand, .copySessionID:
            return nil
        }
    }

    public var primaryAccessibilityHint: String {
        switch kind {
        case .openInCodex:
            return "Opens the validated Codex conversation link on click"
        case .copyClaudeResumeCommand:
            return "Copies the validated Claude Code resume command without executing it"
        case .copySessionID:
            return "Copies the self-reported session identifier to the clipboard"
        }
    }

    public var unavailableAccessibilityHint: String? {
        switch kind {
        case .openInCodex:
            return "Codex is not available to open this link. Copies the validated Codex link to the clipboard."
        case .copyClaudeResumeCommand, .copySessionID:
            return nil
        }
    }
}

public enum ReviewInboxChangeKind: Hashable, Codable, Sendable {
    case added
    case modified
    case renamed(previousRelativePath: String?)
    case deleted
    case reviewRequested

    public var badgeLabel: String {
        switch self {
        case .added: return "New"
        case .modified: return "Changed"
        case .renamed: return "Renamed"
        case .deleted: return "Removed"
        case .reviewRequested: return "Requested"
        }
    }

    public var systemImage: String {
        switch self {
        case .added: return "plus.circle.fill"
        case .modified: return "pencil.circle.fill"
        case .renamed: return "arrow.right.circle.fill"
        case .deleted: return "minus.circle.fill"
        case .reviewRequested: return "tray.and.arrow.down.fill"
        }
    }
}

public enum ReviewInboxPresentationFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case needsReview
    case unread
    case readPending
    case reviewed
    case all

    public static let defaultFilter: ReviewInboxPresentationFilter = .needsReview

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .needsReview: return "Needs Review"
        case .unread: return "Unread"
        case .readPending: return "Read · Pending"
        case .reviewed: return "Reviewed"
        case .all: return "All"
        }
    }
}

public struct ReviewInboxRowItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let documentID: DocumentID
    /// Preferred display title (uses sanitized `submittedTitle` when provided, otherwise `documentTitle`).
    public let title: String
    /// Underlying document title on disk, preserved even when a submitted title overrides `title`.
    public let documentTitle: String
    /// Optional sanitized title provided by the submission metadata.
    public let submittedTitle: String?
    /// Optional sanitized short message provided by the submission metadata.
    public let submissionMessage: String?
    /// Optional self-reported agent attribution label (plain untrusted context, not verified).
    public let agentName: String?
    /// Optional validated conversation action derived from `ReviewSessionReference`.
    public let conversationAction: ReviewInboxConversationAction?
    public let fileName: String
    public let relativePath: String
    public let libraryName: String
    public let format: DocumentFormat
    public let revisionState: ReviewInboxRevisionState
    public let changeKind: ReviewInboxChangeKind
    public let revisionLabel: String?
    public let changeSummary: String?
    public let detectedAt: Date?
    public let submittedAt: Date?
    public let submittedRevision: String?
    public let isDuplicateFileName: Bool
    public let isReviewRequested: Bool
    public let isAutomaticSubmission: Bool
    public let isModifiedSinceSubmission: Bool

    public init(
        id: String? = nil,
        documentID: DocumentID,
        title: String,
        fileName: String? = nil,
        relativePath: String? = nil,
        libraryName: String,
        format: DocumentFormat? = nil,
        revisionState: ReviewInboxRevisionState,
        changeKind: ReviewInboxChangeKind = .modified,
        revisionLabel: String? = nil,
        changeSummary: String? = nil,
        detectedAt: Date? = nil,
        isDuplicateFileName: Bool = false,
        isReviewRequested: Bool = false,
        documentTitle: String? = nil,
        submittedTitle: String? = nil,
        submissionMessage: String? = nil,
        agentName: String? = nil,
        session: ReviewSessionReference? = nil,
        conversationAction: ReviewInboxConversationAction? = nil,
        isAutomaticSubmission: Bool = false,
        isModifiedSinceSubmission: Bool = false,
        submittedAt: Date? = nil,
        submittedRevision: String? = nil
    ) {
        let resolvedRelativePath = relativePath ?? documentID.relativePath
        let resolvedFileName = fileName ?? documentID.fileName
        let resolvedFormat = format ?? documentID.format

        let normalizedMetadata = ReviewSubmissionMetadata(
            title: submittedTitle,
            message: submissionMessage,
            agent: agentName,
            session: session
        )
        let cleanDocTitle = ReviewSubmissionMetadata.sanitizeText(
            documentTitle ?? title,
            maxUTF8Bytes: ReviewSubmissionMetadata.maxTitleUTF8Bytes,
            allowNewlines: false
        ) ?? resolvedFileName
        let cleanSubmittedTitle = normalizedMetadata.title
        let cleanDisplayTitle = cleanSubmittedTitle
            ?? ReviewSubmissionMetadata.sanitizeText(
                title,
                maxUTF8Bytes: ReviewSubmissionMetadata.maxTitleUTF8Bytes,
                allowNewlines: false
            )
            ?? cleanDocTitle

        self.id = id ?? "\(documentID.libraryID.uuidString)::\(resolvedRelativePath)::\(revisionState.currentRevisionID)"
        self.documentID = documentID
        self.title = cleanDisplayTitle
        self.documentTitle = cleanDocTitle
        self.submittedTitle = cleanSubmittedTitle
        self.submissionMessage = normalizedMetadata.message
        self.agentName = normalizedMetadata.agent
        self.conversationAction = conversationAction ?? ReviewInboxConversationAction.resolve(from: normalizedMetadata.session)
        self.fileName = resolvedFileName
        self.relativePath = resolvedRelativePath
        self.libraryName = libraryName
        self.format = resolvedFormat
        self.revisionState = revisionState
        self.changeKind = changeKind
        self.revisionLabel = revisionLabel
        self.changeSummary = changeSummary
        self.detectedAt = detectedAt ?? submittedAt
        self.submittedAt = submittedAt
        self.submittedRevision = submittedRevision
        self.isDuplicateFileName = isDuplicateFileName
        self.isReviewRequested = isReviewRequested
        self.isAutomaticSubmission = isAutomaticSubmission
        self.isModifiedSinceSubmission = isModifiedSinceSubmission
    }

    public init(
        id: String? = nil,
        documentID: DocumentID,
        title: String,
        fileName: String? = nil,
        relativePath: String? = nil,
        libraryName: String,
        format: DocumentFormat? = nil,
        revisionID: String = "current",
        readState: ReviewInboxReadState,
        reviewState: ReviewInboxReviewState,
        changeKind: ReviewInboxChangeKind = .modified,
        revisionLabel: String? = nil,
        changeSummary: String? = nil,
        detectedAt: Date? = nil,
        readAt: Date? = nil,
        reviewedAt: Date? = nil,
        isDuplicateFileName: Bool = false,
        isReviewRequested: Bool = false,
        documentTitle: String? = nil,
        submittedTitle: String? = nil,
        submissionMessage: String? = nil,
        agentName: String? = nil,
        session: ReviewSessionReference? = nil,
        conversationAction: ReviewInboxConversationAction? = nil,
        isAutomaticSubmission: Bool = false,
        isModifiedSinceSubmission: Bool = false,
        submittedAt: Date? = nil,
        submittedRevision: String? = nil
    ) {
        self.init(
            id: id,
            documentID: documentID,
            title: title,
            fileName: fileName,
            relativePath: relativePath,
            libraryName: libraryName,
            format: format,
            revisionState: ReviewInboxRevisionState(
                currentRevisionID: revisionID,
                readState: readState,
                reviewState: reviewState,
                lastReadAt: readAt,
                lastReviewedAt: reviewedAt
            ),
            changeKind: changeKind,
            revisionLabel: revisionLabel,
            changeSummary: changeSummary,
            detectedAt: detectedAt,
            isDuplicateFileName: isDuplicateFileName,
            isReviewRequested: isReviewRequested,
            documentTitle: documentTitle,
            submittedTitle: submittedTitle,
            submissionMessage: submissionMessage,
            agentName: agentName,
            session: session,
            conversationAction: conversationAction,
            isAutomaticSubmission: isAutomaticSubmission,
            isModifiedSinceSubmission: isModifiedSinceSubmission,
            submittedAt: submittedAt,
            submittedRevision: submittedRevision
        )
    }

    public var readState: ReviewInboxReadState { revisionState.readState }
    public var reviewState: ReviewInboxReviewState { revisionState.reviewState }
    public var isUnread: Bool { revisionState.isUnread }
    public var isRead: Bool { revisionState.isRead }
    public var needsReview: Bool { revisionState.needsReview }
    public var isReviewed: Bool { revisionState.isReviewed }
    public var isReadPendingReview: Bool { revisionState.isReadPendingReview }
    public var isUnreadPendingReview: Bool { revisionState.isUnreadPendingReview }
    public var readAt: Date? { revisionState.lastReadAt }
    public var reviewedAt: Date? { revisionState.lastReviewedAt }

    /// Preferred timestamp for displaying when this item entered Inbox (prefers `submittedAt`).
    public var activityTimestamp: Date? {
        submittedAt ?? detectedAt
    }

    public var canOpenDocument: Bool {
        changeKind != .deleted
    }

    /// Single-line plain-text preview of `title` with whitespace runs collapsed for compact rows.
    /// Preserves all characters; visual clipping is applied by SwiftUI line limits while the full
    /// `title` stays available for tooltips and accessibility.
    public var titlePreview: String {
        Self.collapsedSingleLinePreview(title)
    }

    /// Single-line plain-text preview of `agentName` for compact rows.
    public var agentNamePreview: String? {
        agentName.map(Self.collapsedSingleLinePreview)
    }

    /// Single-line plain-text preview of `submissionMessage` with newlines and whitespace runs
    /// collapsed so compact row previews stay dense while the full `submissionMessage` remains
    /// accessible via help and VoiceOver.
    public var submissionMessagePreview: String? {
        submissionMessage.map(Self.collapsedSingleLinePreview)
    }

    /// Accurate status indicator tooltip that never claims a reviewed document was never opened
    /// when a later edit on disk makes the current revision unread.
    public var statusIndicatorHelpText: String {
        switch (readState, reviewState) {
        case (.unread, .needsReview):
            if revisionState.hasUpdatedSinceLastRead {
                return "Newer revision not yet opened; awaiting review"
            }
            return "Unread submission awaiting review"

        case (.read, .needsReview):
            return "Read submission awaiting Mark Reviewed"

        case (.read, .reviewed):
            return "Read and marked reviewed in Inbox"

        case (.unread, .reviewed):
            if revisionState.hasUpdatedSinceLastRead {
                return isModifiedSinceSubmission
                    ? "Marked reviewed in Inbox; newer edits on disk have not been opened"
                    : "Marked reviewed in Inbox; newer revision has not been opened"
            }
            if isModifiedSinceSubmission {
                return "Marked reviewed in Inbox; modified on disk since submission"
            }
            return "Marked reviewed in Inbox without opening"
        }
    }

    /// Accurate VoiceOver read/review status description that reflects prior reads across later edits.
    public var accessibleStatusDescription: String {
        switch (readState, reviewState) {
        case (.unread, .needsReview):
            if revisionState.hasUpdatedSinceLastRead {
                return "Newer revision unread, Needs review"
            }
            return "Unread, Needs review"

        case (.read, .needsReview):
            return "Read, Needs review"

        case (.read, .reviewed):
            return "Read, Reviewed in Inbox"

        case (.unread, .reviewed):
            if revisionState.hasUpdatedSinceLastRead {
                return isModifiedSinceSubmission
                    ? "Reviewed in Inbox, previously read, newer edits unread"
                    : "Reviewed in Inbox, previously read, newer revision unread"
            }
            if isModifiedSinceSubmission {
                return "Reviewed in Inbox, current revision unread"
            }
            return "Reviewed in Inbox without opening"
        }
    }

    private static func collapsedSingleLinePreview(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    public func updatingRevisionState(_ next: ReviewInboxRevisionState, revisionLabel: String? = nil) -> ReviewInboxRowItem {
        ReviewInboxRowItem(
            documentID: documentID,
            title: title,
            fileName: fileName,
            relativePath: relativePath,
            libraryName: libraryName,
            format: format,
            revisionState: next,
            changeKind: changeKind,
            revisionLabel: revisionLabel ?? self.revisionLabel,
            changeSummary: changeSummary,
            detectedAt: detectedAt,
            isDuplicateFileName: isDuplicateFileName,
            isReviewRequested: isReviewRequested,
            documentTitle: documentTitle,
            submittedTitle: submittedTitle,
            submissionMessage: submissionMessage,
            agentName: agentName,
            conversationAction: conversationAction,
            isAutomaticSubmission: isAutomaticSubmission,
            isModifiedSinceSubmission: isModifiedSinceSubmission,
            submittedAt: submittedAt,
            submittedRevision: submittedRevision
        )
    }
}

public struct ReviewInboxPresentationCounts: Equatable, Sendable {
    /// Total entries awaiting explicit review (`unreadNeedsReview + readNeedsReview`).
    public let needsReview: Int
    /// Total pending entries whose current revision has not yet been opened/read (`unreadNeedsReview`),
    /// matching store Inbox unread counts and excluding reviewed submissions.
    public let unread: Int
    /// Entries whose current revision is unopened and still awaiting explicit review.
    public let unreadNeedsReview: Int
    /// Entries whose current revision has been opened/read and still awaits explicit review.
    public let readNeedsReview: Int
    /// Total entries explicitly marked reviewed in Inbox.
    public let reviewed: Int
    /// Total entries in scope (`needsReview + reviewed`).
    public var total: Int { needsReview + reviewed }

    public init(
        needsReview: Int,
        unread: Int,
        unreadNeedsReview: Int,
        readNeedsReview: Int,
        reviewed: Int
    ) {
        self.needsReview = max(0, needsReview)
        self.unread = max(0, unread)
        self.unreadNeedsReview = max(0, unreadNeedsReview)
        self.readNeedsReview = max(0, readNeedsReview)
        self.reviewed = max(0, reviewed)
    }
}

public struct ReviewInboxBulkReviewAction: Equatable, Sendable {
    public let targets: [ReviewInboxRowItem]
    public let buttonTitle: String
    public let accessibilityLabel: String
    public let helpText: String

    public init(
        targets: [ReviewInboxRowItem],
        buttonTitle: String,
        accessibilityLabel: String,
        helpText: String
    ) {
        self.targets = targets
        self.buttonTitle = buttonTitle
        self.accessibilityLabel = accessibilityLabel
        self.helpText = helpText
    }
}

public enum ReviewInboxEmptyStateKind: Equatable, Sendable {
    case noLibraries
    case awaitingBaseline
    case allCaughtUp(reviewedCount: Int)
    case noUnreadItems(readPendingCount: Int, reviewedCount: Int)
    case noReadPendingItems(unreadPendingCount: Int, reviewedCount: Int)
    case noReviewedItems(needsReviewCount: Int)
    case emptyInbox
}

public enum ReviewInboxPresentation {
    public static func counts(
        for entries: [ReviewInboxRowItem],
        scopeLibraryID: UUID? = nil
    ) -> ReviewInboxPresentationCounts {
        let scoped = scopeLibraryID.map { libID in
            entries.filter { $0.documentID.libraryID == libID }
        } ?? entries

        var needsReviewCount = 0
        var unreadCount = 0
        var unreadPendingCount = 0
        var readPendingCount = 0
        var reviewedCount = 0

        for entry in scoped {
            if entry.needsReview {
                needsReviewCount += 1
                if entry.isUnread {
                    unreadCount += 1
                    unreadPendingCount += 1
                } else {
                    readPendingCount += 1
                }
            } else {
                reviewedCount += 1
            }
        }

        return ReviewInboxPresentationCounts(
            needsReview: needsReviewCount,
            unread: unreadCount,
            unreadNeedsReview: unreadPendingCount,
            readNeedsReview: readPendingCount,
            reviewed: reviewedCount
        )
    }

    public static func filteredEntries(
        _ entries: [ReviewInboxRowItem],
        filter: ReviewInboxPresentationFilter,
        scopeLibraryID: UUID? = nil
    ) -> [ReviewInboxRowItem] {
        entries.filter { entry in
            if let scopeLibraryID, entry.documentID.libraryID != scopeLibraryID {
                return false
            }
            switch filter {
            case .needsReview:
                return entry.needsReview
            case .unread:
                return entry.isUnreadPendingReview
            case .readPending:
                return entry.isReadPendingReview
            case .reviewed:
                return entry.isReviewed
            case .all:
                return true
            }
        }
    }

    /// Computes the strictly scoped bulk-review action for the currently visible pending entries.
    /// Returns `nil` when there are no pending entries visible under the active filter and library scope.
    public static func bulkReviewAction(
        entries: [ReviewInboxRowItem],
        filter: ReviewInboxPresentationFilter,
        scopeLibraryID: UUID? = nil,
        scopeLibraryName: String? = nil
    ) -> ReviewInboxBulkReviewAction? {
        guard filter != .reviewed else { return nil }
        let targets = filteredEntries(entries, filter: filter, scopeLibraryID: scopeLibraryID)
            .filter(\.needsReview)
        guard !targets.isEmpty else { return nil }

        let count = targets.count
        let scopePhrase = scopeLibraryName.map { "in “\($0)”" } ?? "across all libraries"
        let itemWord = count == 1 ? "submission" : "submissions"

        let buttonTitle: String
        let subsetDescription: String
        switch filter {
        case .needsReview, .all:
            buttonTitle = scopeLibraryName == nil ? "Mark All Reviewed" : "Mark Library Reviewed"
            subsetDescription = "pending \(itemWord)"
        case .unread:
            buttonTitle = "Mark Unread Reviewed"
            subsetDescription = "unread pending \(itemWord)"
        case .readPending:
            buttonTitle = "Mark Read Reviewed"
            subsetDescription = "read pending \(itemWord)"
        case .reviewed:
            return nil
        }

        return ReviewInboxBulkReviewAction(
            targets: targets,
            buttonTitle: buttonTitle,
            accessibilityLabel: "Mark \(count) \(subsetDescription) \(scopePhrase) as reviewed in Inbox",
            helpText: "Explicitly mark \(count) \(subsetDescription) \(scopePhrase) as reviewed in your Inbox. Does not change read history or approve documents."
        )
    }

    public static func duplicateFileNames(in entries: [ReviewInboxRowItem]) -> Set<String> {
        var counts: [String: Int] = [:]
        for entry in entries {
            counts[entry.fileName.lowercased(), default: 0] += 1
        }
        return Set(counts.filter { $0.value > 1 }.keys)
    }

    /// Formats a calm, compact submission timestamp suitable for narrow macOS list rows.
    public static func compactTimestamp(
        _ date: Date,
        relativeTo now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        let elapsed = now.timeIntervalSince(date)
        if elapsed < 60 {
            return "Just now"
        }
        if elapsed < 3_600 {
            let minutes = Int(elapsed / 60)
            return "\(minutes)m ago"
        }
        if elapsed < 86_400 {
            let hours = Int(elapsed / 3_600)
            return "\(hours)h ago"
        }
        if calendar.isDate(date, inSameDayAs: calendar.date(byAdding: .day, value: -1, to: now) ?? now) {
            return "Yesterday"
        }
        if elapsed < 7 * 86_400 {
            let days = max(2, Int(elapsed / 86_400))
            return "\(days)d ago"
        }

        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        let formatStyle: Date.FormatStyle = sameYear
            ? Date.FormatStyle(locale: locale).month(.abbreviated).day()
            : Date.FormatStyle(locale: locale).month(.abbreviated).day().year()
        return date.formatted(formatStyle)
    }

    /// Formats a full date and time for tooltips and accessibility labels.
    public static func fullTimestamp(
        _ date: Date,
        locale: Locale = .current
    ) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale))
    }

    public static func emptyState(
        hasConnectedLibraries: Bool,
        baselineEstablished: Bool,
        allEntries: [ReviewInboxRowItem],
        visibleEntries: [ReviewInboxRowItem],
        filter: ReviewInboxPresentationFilter,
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

        if summary.total == 0 {
            return .emptyInbox
        }

        switch filter {
        case .needsReview:
            return .allCaughtUp(reviewedCount: summary.reviewed)
        case .unread:
            return .noUnreadItems(
                readPendingCount: summary.readNeedsReview,
                reviewedCount: summary.reviewed
            )
        case .readPending:
            return .noReadPendingItems(
                unreadPendingCount: summary.unreadNeedsReview,
                reviewedCount: summary.reviewed
            )
        case .reviewed:
            return .noReviewedItems(needsReviewCount: summary.needsReview)
        case .all:
            return .emptyInbox
        }
    }
}
