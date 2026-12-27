import Foundation

/// Only the registration fields that affect search. In particular, never retain
/// a library's reading positions as part of a cache key.
package struct SearchLibraryScope: Equatable, Sendable {
    package let id: UUID
    private let root: LibraryRootIdentity?
    private let path: String
    private let exclusions: [String]

    package init(_ library: LibraryRecord) {
        id = library.id
        root = library.rootIdentity
        path = library.rootPath
        exclusions = library.exclusions
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        // fnmatch receives the original bytes, even for canonically equivalent globs.
        lhs.id == rhs.id && lhs.sameRoot(as: rhs) &&
            lhs.exclusions.elementsEqual(rhs.exclusions) { $0.utf8.elementsEqual($1.utf8) }
    }

    package func sameRoot(as other: Self) -> Bool {
        root == other.root && path.utf8.elementsEqual(other.path.utf8)
    }

    package func accepts(_ snapshot: LibrarySnapshot) -> Bool {
        guard id == snapshot.libraryID else { return false }
        guard let scanned = snapshot.scannedRootIdentity, let root else { return snapshot.rootPath == path }
        // The snapshot coordinator verified the volume. A remount can give
        // the same volume a different device number from the saved registration.
        return scanned.fileNumber == root.fileNumber && (root.volumeUUID != nil || scanned.systemNumber == root.systemNumber)
    }

    /// The monitor can be a notification behind a disconnect or replacement.
    /// Check on the query worker, never while drawing the list.
    package var isReachable: Bool {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard let root else { return LibraryFileSystem.isDirectoryAvailable(url) }
        guard let current = LibraryRootIdentity.capture(at: url) else { return false }
        return root.matches(current)
    }

    package static func eligible(in libraries: [Self], documents: [UUID: [DocumentItem]],
                                 snapshots: [UUID: LibrarySnapshot], indexed: Bool) -> Set<DocumentID> {
        var ids = Set<DocumentID>()
        ids.reserveCapacity(libraries.reduce(0) { $0 + (documents[$1.id]?.count ?? 0) })
        for library in libraries {
            guard let snapshot = snapshots[library.id], library.accepts(snapshot) else { continue }
            let rules = LibraryFileSystem.ExclusionRules(library.exclusions)
            for item in documents[library.id] ?? [] {
                let id = item.id
                guard id.libraryID == library.id, !rules.excludes(id.relativePath) else { continue }
                // A cloud placeholder still belongs in a reading-only collection.
                // A stale indexed copy cannot speak for its unavailable content.
                if indexed, item.isCloudOnly || snapshot.isAwaitingContent(id) { continue }
                ids.insert(id)
            }
        }
        return ids
    }
}

package extension SavedSearch {
    var needsIndex: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func connected(_ libraries: [LibraryRecord], offline: Set<UUID>) -> [LibraryRecord] {
        libraries.filter { !offline.contains($0.id) && (scope.libraryID == nil || scope.libraryID == $0.id) }
    }

    func members(eligible: Set<DocumentID>, matches: Set<DocumentID>, read: Set<DocumentID>, changed: Set<DocumentID>,
                 favorites: Set<DocumentID>, retained: DocumentID?) -> Set<DocumentID> {
        var ids = needsIndex ? eligible.intersection(matches) : eligible
        if reading.favoritesOnly { ids.formIntersection(favorites) }
        switch reading.status {
        case .any: break
        case .read: ids.formIntersection(read)
        case .unread, .changedSinceLastRead:
            // Retention only relaxes the reading rule. It can't bring a note
            // back across a scope change, a removed star or a lost index match.
            let keep = retained.flatMap { ids.contains($0) ? $0 : nil }
            if reading.status == .unread { ids.subtract(read) }
            else { ids.formIntersection(changed) }
            if let keep { ids.insert(keep) }
        }
        return ids
    }
}
