import Foundation
import NeonInkCore

/// A catalog file, a recorded edit or an expandable session.
public struct RecentlyChangedRowItem: Identifiable, Hashable, Sendable {
    var editID: UUID?
    var agentName: String?
    var session: ChangeSession?
    var files: [Self] = []
    var sessionDate: Date?
    var sectionDate: Date? { sessionDate ?? modifiedAt }
    var editCount = 1
    /// Title and operation supplied with the recorded edit. Neither identifies who made it.
    var suppliedTitle: String?
    var operation: AgentEdit.Operation?
    /// The version this edit saved. A row for the file itself has none.
    var revision: String?
    var availability = ChangeAvailability.current
    var available: Bool { availability == .current }
    var superseded: Bool { availability == .superseded }
    public let documentID: DocumentID
    public let title: String
    public let fileName: String
    public let relativePath: String
    public let libraryName: String
    public let format: DocumentFormat
    public let modifiedAt: Date?

    public init(
        documentID: DocumentID,
        title: String,
        fileName: String? = nil,
        relativePath: String? = nil,
        libraryName: String,
        format: DocumentFormat? = nil,
        modifiedAt: Date?
    ) {
        self.documentID = documentID
        self.title = title
        self.fileName = fileName ?? documentID.fileName
        self.relativePath = relativePath ?? documentID.relativePath
        self.libraryName = libraryName
        self.format = format ?? documentID.format
        self.modifiedAt = modifiedAt
    }

    public init(item: DocumentItem, libraryName: String) {
        self.init(
            documentID: item.id,
            title: item.title,
            fileName: item.fileName,
            relativePath: item.relativePath,
            libraryName: libraryName,
            format: item.format,
            modifiedAt: item.modifiedAt
        )
    }
}

public enum RecentlyChangedEmptyStateKind: Equatable, Sendable {
    case noLibraries
    case scanning
    case loading
    case scopedLibraryOffline(libraryID: UUID, libraryName: String, hasOtherConnectedLibraries: Bool)
    case allLibrariesOffline
    case noNewChanges
    case noDocuments(scopedLibraryName: String?, canBroadenToAllLibraries: Bool)
}

/// Immutable, `Sendable` per-library catalog input for building Changes snapshots off the main actor.
public struct RecentlyChangedLibraryInput: Sendable {
    public let libraryID: UUID
    public let displayName: String
    public let items: [DocumentItem]

    public init(libraryID: UUID, displayName: String, items: [DocumentItem]) {
        self.libraryID = libraryID
        self.displayName = displayName
        self.items = items
    }
}

/// A resolved scope can look up its sorted rows and duplicate filenames directly.
/// Resolving the scope and expanding sessions are separate from this lookup.
public struct RecentlyChangedSnapshot: Equatable, Sendable {
    public let allItems: [RecentlyChangedRowItem]
    public let allDuplicateFileNames: Set<String>
    public let itemsByLibraryID: [UUID: [RecentlyChangedRowItem]]
    public let duplicateFileNamesByLibraryID: [UUID: Set<String>]

    public static let empty = RecentlyChangedSnapshot(
        allItems: [],
        allDuplicateFileNames: [],
        itemsByLibraryID: [:],
        duplicateFileNamesByLibraryID: [:]
    )

    public init(
        allItems: [RecentlyChangedRowItem],
        allDuplicateFileNames: Set<String>,
        itemsByLibraryID: [UUID: [RecentlyChangedRowItem]],
        duplicateFileNamesByLibraryID: [UUID: Set<String>]
    ) {
        self.allItems = allItems
        self.allDuplicateFileNames = allDuplicateFileNames
        self.itemsByLibraryID = itemsByLibraryID
        self.duplicateFileNamesByLibraryID = duplicateFileNamesByLibraryID
    }

    public func items(
        for scope: FullTextSearchScope,
        availableLibraries: [SearchLibraryOption]
    ) -> [RecentlyChangedRowItem] {
        let effectiveScope = FullTextSearchPresentation.resolvedScope(
            scope,
            availableLibraries: availableLibraries
        )
        switch effectiveScope {
        case .allLibraries:
            return allItems
        case .library(let libraryID):
            return itemsByLibraryID[libraryID] ?? []
        }
    }

    public func duplicateFileNames(
        for scope: FullTextSearchScope,
        availableLibraries: [SearchLibraryOption]
    ) -> Set<String> {
        let effectiveScope = FullTextSearchPresentation.resolvedScope(
            scope,
            availableLibraries: availableLibraries
        )
        switch effectiveScope {
        case .allLibraries:
            return allDuplicateFileNames
        case .library(let libraryID):
            return duplicateFileNamesByLibraryID[libraryID] ?? []
        }
    }
}

public enum RecentlyChangedPresentation {
    /// Sort by newest `modifiedAt` first (`nil` last), then library display name,
    /// relative path, and library UUID. Stable sorting preserves input order for edits
    /// to the same file with identical timestamps.
    public static func areInNewestFirstOrder(
        _ lhs: RecentlyChangedRowItem,
        _ rhs: RecentlyChangedRowItem
    ) -> Bool {
        switch (lhs.modifiedAt, rhs.modifiedAt) {
        case (let lhsDate?, let rhsDate?):
            if lhsDate != rhsDate {
                return lhsDate > rhsDate
            }
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        case (nil, nil):
            break
        }

        let libraryOrder = lhs.libraryName.localizedCaseInsensitiveCompare(rhs.libraryName)
        if libraryOrder != .orderedSame {
            return libraryOrder == .orderedAscending
        }
        if lhs.libraryName != rhs.libraryName {
            return lhs.libraryName < rhs.libraryName
        }

        let pathOrder = lhs.relativePath.localizedCaseInsensitiveCompare(rhs.relativePath)
        if pathOrder != .orderedSame {
            return pathOrder == .orderedAscending
        }
        if lhs.relativePath != rhs.relativePath {
            return lhs.relativePath < rhs.relativePath
        }

        return lhs.documentID.libraryID.uuidString < rhs.documentID.libraryID.uuidString
    }

    /// Captures only currently connected, non-empty libraries as `Sendable` inputs for off-main sorting.
    public static func connectedLibraryInputs(
        libraries: [LibraryRecord],
        documentsByLibrary: [UUID: [DocumentItem]],
        offlineLibraryIDs: Set<UUID>
    ) -> [RecentlyChangedLibraryInput] {
        var inputs: [RecentlyChangedLibraryInput] = []
        inputs.reserveCapacity(libraries.count)
        for library in libraries where !offlineLibraryIDs.contains(library.id) {
            guard let items = documentsByLibrary[library.id], !items.isEmpty else { continue }
            inputs.append(
                RecentlyChangedLibraryInput(
                    libraryID: library.id,
                    displayName: library.displayName,
                    items: items
                )
            )
        }
        return inputs
    }

    /// Builds a sorted, scope-indexed snapshot across all connected libraries.
    public static func buildSnapshot(
        libraries: [LibraryRecord],
        documentsByLibrary: [UUID: [DocumentItem]],
        offlineLibraryIDs: Set<UUID>
    ) -> RecentlyChangedSnapshot {
        let inputs = connectedLibraryInputs(
            libraries: libraries,
            documentsByLibrary: documentsByLibrary,
            offlineLibraryIDs: offlineLibraryIDs
        )
        return buildSnapshot(from: inputs)
    }

    /// Pure `Sendable` snapshot builder suitable for running off the main actor.
    public static func buildSnapshot(
        from inputs: [RecentlyChangedLibraryInput], agentRows: [RecentlyChangedRowItem] = []
    ) -> RecentlyChangedSnapshot {
        let totalCount = inputs.reduce(0) { $0 + $1.items.count }
        guard totalCount > 0 || !agentRows.isEmpty else { return .empty }

        var allItems = agentRows
        let matched = Set(agentRows.lazy.filter(\.available).map(\.documentID))
        allItems.reserveCapacity(totalCount + agentRows.count - matched.count)
        for input in inputs {
            for item in input.items where !matched.contains(item.id) {
                allItems.append(RecentlyChangedRowItem(item: item, libraryName: input.displayName))
            }
        }
        allItems.sort(by: areInNewestFirstOrder)

        var allSeen: Set<String> = []
        allSeen.reserveCapacity(allItems.count)
        var allDuplicates: Set<String> = []

        if agentRows.isEmpty, inputs.count == 1, let onlyLibraryID = inputs.first?.libraryID {
            for item in allItems {
                let lowered = item.fileName.lowercased()
                if !allSeen.insert(lowered).inserted {
                    allDuplicates.insert(lowered)
                }
            }
            return RecentlyChangedSnapshot(
                allItems: allItems,
                allDuplicateFileNames: allDuplicates,
                itemsByLibraryID: [onlyLibraryID: allItems],
                duplicateFileNamesByLibraryID: [onlyLibraryID: allDuplicates]
            )
        }

        var expectedCountsByLibraryID: [UUID: Int] = [:]
        expectedCountsByLibraryID.reserveCapacity(inputs.count)
        for input in inputs {
            expectedCountsByLibraryID[input.libraryID, default: 0] += input.items.count
        }

        var itemsByLibraryID: [UUID: [RecentlyChangedRowItem]] = [:]
        itemsByLibraryID.reserveCapacity(expectedCountsByLibraryID.count)
        var seenByLibraryID: [UUID: Set<String>] = [:]
        seenByLibraryID.reserveCapacity(expectedCountsByLibraryID.count)
        var duplicatesByLibraryID: [UUID: Set<String>] = [:]
        duplicatesByLibraryID.reserveCapacity(expectedCountsByLibraryID.count)

        for (libraryID, expectedCount) in expectedCountsByLibraryID {
            var bucket: [RecentlyChangedRowItem] = []
            bucket.reserveCapacity(expectedCount)
            itemsByLibraryID[libraryID] = bucket
            var seen: Set<String> = []
            seen.reserveCapacity(expectedCount)
            seenByLibraryID[libraryID] = seen
        }

        for item in allItems {
            let libraryID = item.documentID.libraryID
            // A single offline library has its own reconnect state instead of a list.
            if item.availability == .offline { continue }
            itemsByLibraryID[libraryID, default: []].append(item)

            let lowered = item.fileName.lowercased()
            if !allSeen.insert(lowered).inserted {
                allDuplicates.insert(lowered)
            }
            if !seenByLibraryID[libraryID, default: []].insert(lowered).inserted {
                duplicatesByLibraryID[libraryID, default: []].insert(lowered)
            }
        }

        if agentRows.contains(where: { $0.session != nil }) {
            allItems = grouped(allItems)
            itemsByLibraryID = itemsByLibraryID.mapValues(grouped)
        }
        return RecentlyChangedSnapshot(
            allItems: allItems,
            allDuplicateFileNames: allDuplicates,
            itemsByLibraryID: itemsByLibraryID,
            duplicateFileNamesByLibraryID: duplicatesByLibraryID
        )
    }

    public static func emptyState(
        libraries: [SearchLibraryOption],
        scope: FullTextSearchScope,
        visibleItems: [RecentlyChangedRowItem],
        scanningLibraryIDs: Set<UUID>,
        isLoading: Bool = false,
        showOnlyChangesSinceReading: Bool = false
    ) -> RecentlyChangedEmptyStateKind? {
        if libraries.isEmpty {
            return .noLibraries
        }

        let effectiveScope = FullTextSearchPresentation.resolvedScope(
            scope,
            availableLibraries: libraries
        )

        // Sessions stay readable while one library is offline. With none connected, reconnecting comes first.
        if effectiveScope == .allLibraries, libraries.allSatisfy(\.isOffline) {
            return .allLibrariesOffline
        }

        if case .library(let libID) = effectiveScope,
           let scopedLibrary = libraries.first(where: { $0.id == libID }) {
            if scopedLibrary.isOffline {
                let hasOtherConnected = libraries.contains { $0.id != libID && !$0.isOffline }
                return .scopedLibraryOffline(
                    libraryID: libID,
                    libraryName: scopedLibrary.displayName,
                    hasOtherConnectedLibraries: hasOtherConnected
                )
            }
            if !visibleItems.isEmpty {
                return nil
            }
            if scanningLibraryIDs.contains(libID) {
                return .scanning
            }
            if isLoading {
                return .loading
            }
            if showOnlyChangesSinceReading { return .noNewChanges }
            let canBroaden = libraries.contains { $0.id != libID && !$0.isOffline }
            return .noDocuments(
                scopedLibraryName: scopedLibrary.displayName,
                canBroadenToAllLibraries: canBroaden
            )
        }

        if !visibleItems.isEmpty {
            return nil
        }

        let hasOnlineScanningLibrary = libraries.contains { !$0.isOffline && scanningLibraryIDs.contains($0.id) }
        if hasOnlineScanningLibrary {
            return .scanning
        }

        if isLoading {
            return .loading
        }

        return showOnlyChangesSinceReading ? .noNewChanges : .noDocuments(scopedLibraryName: nil, canBroadenToAllLibraries: false)
    }

    public static func fullTimestampDescription(
        for date: Date?,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String? {
        guard let date else { return nil }
        let style = Date.FormatStyle(
            date: .abbreviated,
            time: .shortened,
            locale: locale,
            calendar: calendar,
            timeZone: calendar.timeZone
        )
        return date.formatted(style)
    }
}
