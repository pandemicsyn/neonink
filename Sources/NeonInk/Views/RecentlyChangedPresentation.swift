import Foundation
import NeonInkCore

/// Presentation row model for the Recently Changed middle pane, derived directly
/// from existing catalog `DocumentItem` modification dates without extra storage.
public struct RecentlyChangedRowItem: Identifiable, Hashable, Sendable {
    public var id: DocumentID { documentID }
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

/// Immutable, `Sendable` per-library catalog input for building Recently Changed snapshots off the main actor.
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

/// Pre-sorted, scope-indexed Recently Changed results computed in a single pass so scope switches
/// and UI updates stay O(1) without re-sorting or recomputing duplicate filename sets.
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
    /// Strict total order: newest `modifiedAt` first (`nil` last), then library display name,
    /// relative path, and library UUID for deterministic tie-breaking across libraries.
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

    /// Builds a sorted, scope-indexed snapshot across all connected libraries in one pass.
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
        from inputs: [RecentlyChangedLibraryInput]
    ) -> RecentlyChangedSnapshot {
        let totalCount = inputs.reduce(0) { $0 + $1.items.count }
        guard totalCount > 0 else { return .empty }

        var allItems: [RecentlyChangedRowItem] = []
        allItems.reserveCapacity(totalCount)
        for input in inputs {
            for item in input.items {
                allItems.append(RecentlyChangedRowItem(item: item, libraryName: input.displayName))
            }
        }
        allItems.sort(by: areInNewestFirstOrder)

        var allSeen: Set<String> = []
        allSeen.reserveCapacity(allItems.count)
        var allDuplicates: Set<String> = []

        if inputs.count == 1, let onlyLibraryID = inputs.first?.libraryID {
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
            itemsByLibraryID[libraryID, default: []].append(item)

            let lowered = item.fileName.lowercased()
            if !allSeen.insert(lowered).inserted {
                allDuplicates.insert(lowered)
            }
            if !seenByLibraryID[libraryID, default: []].insert(lowered).inserted {
                duplicatesByLibraryID[libraryID, default: []].insert(lowered)
            }
        }

        return RecentlyChangedSnapshot(
            allItems: allItems,
            allDuplicateFileNames: allDuplicates,
            itemsByLibraryID: itemsByLibraryID,
            duplicateFileNamesByLibraryID: duplicatesByLibraryID
        )
    }

    /// Builds a sorted Recently Changed list across all currently connected libraries.
    /// Offline libraries are excluded so stale catalog entries never surface.
    public static func buildItems(
        libraries: [LibraryRecord],
        documentsByLibrary: [UUID: [DocumentItem]],
        offlineLibraryIDs: Set<UUID>
    ) -> [RecentlyChangedRowItem] {
        var rows: [RecentlyChangedRowItem] = []
        for library in libraries where !offlineLibraryIDs.contains(library.id) {
            guard let items = documentsByLibrary[library.id], !items.isEmpty else { continue }
            rows.reserveCapacity(rows.count + items.count)
            for item in items {
                rows.append(RecentlyChangedRowItem(item: item, libraryName: library.displayName))
            }
        }
        rows.sort(by: areInNewestFirstOrder)
        return rows
    }

    /// Filters a pre-sorted Recently Changed list to the resolved library scope without re-sorting.
    public static func filteredItems(
        _ sortedItems: [RecentlyChangedRowItem],
        scope: FullTextSearchScope,
        availableLibraries: [SearchLibraryOption]
    ) -> [RecentlyChangedRowItem] {
        let effectiveScope = FullTextSearchPresentation.resolvedScope(
            scope,
            availableLibraries: availableLibraries
        )
        switch effectiveScope {
        case .allLibraries:
            return sortedItems
        case .library(let libraryID):
            return sortedItems.filter { $0.documentID.libraryID == libraryID }
        }
    }

    public static func duplicateFileNames(in items: [RecentlyChangedRowItem]) -> Set<String> {
        var seen: Set<String> = []
        seen.reserveCapacity(items.count)
        var duplicates: Set<String> = []
        for item in items {
            let lowered = item.fileName.lowercased()
            if !seen.insert(lowered).inserted {
                duplicates.insert(lowered)
            }
        }
        return duplicates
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

        if libraries.allSatisfy(\.isOffline) {
            return .allLibrariesOffline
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

    public static func formattedTimestamp(
        for date: Date?,
        relativeTo referenceDate: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String? {
        guard let date else { return nil }
        let delta = referenceDate.timeIntervalSince(date)
        if delta >= -60 && delta < 60 {
            return "Just now"
        }
        if delta >= 60 && delta < 3600 {
            let minutes = Int(delta / 60)
            return "\(minutes)m ago"
        }
        if delta >= 3600 && delta < 86400 && calendar.isDate(date, inSameDayAs: referenceDate) {
            let hours = Int(delta / 3600)
            return "\(hours)h ago"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: referenceDate),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }

        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: referenceDate)
        let formatStyle: Date.FormatStyle
        if sameYear {
            formatStyle = Date.FormatStyle(
                locale: locale,
                calendar: calendar,
                timeZone: calendar.timeZone
            )
            .month(.abbreviated)
            .day()
        } else {
            formatStyle = Date.FormatStyle(
                locale: locale,
                calendar: calendar,
                timeZone: calendar.timeZone
            )
            .month(.abbreviated)
            .day()
            .year()
        }
        return date.formatted(formatStyle)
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
