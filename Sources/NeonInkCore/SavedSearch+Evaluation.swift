import Foundation

package extension SavedSearch {
    var needsIndex: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func connected(_ libraries: [LibraryRecord], offline: Set<UUID>) -> [LibraryRecord] {
        libraries.filter { !offline.contains($0.id) && (scope.libraryID == nil || scope.libraryID == $0.id) }
    }

    func members(libraries: [LibraryRecord], offline: Set<UUID>, documents: [UUID: [DocumentItem]],
                 matches: Set<DocumentID>, read: Set<DocumentID>, changed: Set<DocumentID>,
                 favorites: Set<DocumentID>, retained: DocumentID?) -> Set<DocumentID> {
        let indexed = needsIndex
        var ids = Set<DocumentID>()
        for library in connected(libraries, offline: offline) {
            let rules = LibraryFileSystem.normalizedExclusions(library.exclusions)
            for item in documents[library.id] ?? [] {
                let id = item.id
                guard id.libraryID == library.id, !indexed || matches.contains(id),
                      !reading.favoritesOnly || favorites.contains(id),
                      !LibraryFileSystem.isPathExcluded(relativePath: id.relativePath, normalizedExclusions: rules) else { continue }
                switch reading.status {
                case .any: break
                case .unread: guard id == retained || !read.contains(id) else { continue }
                case .changedSinceLastRead: guard id == retained || changed.contains(id) else { continue }
                case .read: guard read.contains(id) else { continue }
                }
                ids.insert(id)
            }
        }
        return ids
    }
}
