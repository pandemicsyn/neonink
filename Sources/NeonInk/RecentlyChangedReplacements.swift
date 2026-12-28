import Foundation
import NeonInkCore

extension RecentlyChangedSnapshot {
    /// A same-path scan keeps the existing sort order except for the affected
    /// files. Recorded edits keep their own timestamps, but a later save can
    /// supersede one, exposing a separate row for the file on disk.
    func replacing(
        _ ids: Set<DocumentID>, in catalog: RecentlyChangedStore.Catalog, records: [AgentEdit]
    ) -> Self? {
        let history = catalog.agentRows(records.filter {
            ids.contains(DocumentID(libraryID: $0.libraryID, relativePath: $0.path))
        })
        let edits = Dictionary(uniqueKeysWithValues: history.compactMap { edit in edit.editID.map { ($0, edit) } })
        let matched = Set(history.lazy.filter(\.available).map(\.documentID))
        let names = Dictionary(uniqueKeysWithValues: catalog.libraries.map { ($0.id, $0.displayName) })
        let affectedLibraries = Set(ids.map(\.libraryID))
        var fresh: [RecentlyChangedRowItem] = []
        for id in ids where !matched.contains(id) {
            guard let name = names[id.libraryID], !catalog.offlineLibraryIDs.contains(id.libraryID),
                  let item = catalog.snapshots[id.libraryID]?.documents[id]?.item else { return nil }
            fresh.append(RecentlyChangedRowItem(item: item, libraryName: name))
        }
        fresh.sort(by: RecentlyChangedPresentation.areInNewestFirstOrder)

        func merge(_ old: [RecentlyChangedRowItem], libraryID: UUID? = nil) -> [RecentlyChangedRowItem] {
            var incoming = (libraryID.map { lib in fresh.filter { $0.documentID.libraryID == lib } } ?? fresh)[...]
            var result: [RecentlyChangedRowItem] = []
            result.reserveCapacity(old.count + incoming.count)
            for row in old {
                if row.editID == nil, ids.contains(row.documentID) { continue }
                while let next = incoming.first, RecentlyChangedPresentation.areInNewestFirstOrder(next, row) {
                    result.append(incoming.removeFirst())
                }
                if row.editID == nil || edits.isEmpty {
                    result.append(row)
                } else {
                    var updated = row.editID.flatMap { edits[$0] } ?? row
                    if !row.files.isEmpty {
                        updated.files = row.files.map { file in file.editID.flatMap { edits[$0] } ?? file }
                    }
                    result.append(updated)
                }
            }
            result.append(contentsOf: incoming)
            return result
        }

        // The duplicate counts are stable unless a recorded edit and the file
        // behind it started or stopped sharing a row.
        let affectedNames = Set(history.map { $0.fileName.lowercased() })
        func duplicates(in rows: [RecentlyChangedRowItem], previous: Set<String>) -> Set<String> {
            guard !affectedNames.isEmpty else { return previous }
            var seen = Set<String>()
            var next = previous.subtracting(affectedNames)
            func visit(_ row: RecentlyChangedRowItem) {
                guard row.availability != .offline else { return }
                let name = row.fileName.lowercased()
                if affectedNames.contains(name), !seen.insert(name).inserted { next.insert(name) }
            }
            for row in rows {
                if row.files.isEmpty { visit(row) } else { row.files.forEach(visit) }
            }
            return next
        }

        let all = merge(allItems)
        let allDuplicates = duplicates(in: all, previous: allDuplicateFileNames)
        var byLibrary = itemsByLibraryID
        var duplicateNames = duplicateFileNamesByLibraryID
        for libraryID in affectedLibraries {
            guard let previous = itemsByLibraryID[libraryID] else { return nil }
            let onlyLibrary = itemsByLibraryID.count == 1 && previous.count == allItems.count && records.isEmpty
            let rows = onlyLibrary ? all : merge(previous, libraryID: libraryID)
            byLibrary[libraryID] = rows
            let names = onlyLibrary ? allDuplicates : duplicates(in: rows, previous: duplicateNames[libraryID] ?? [])
            if !names.isEmpty || onlyLibrary { duplicateNames[libraryID] = names }
            else { duplicateNames[libraryID] = nil }
        }
        return Self(allItems: all, allDuplicateFileNames: allDuplicates, itemsByLibraryID: byLibrary,
                    duplicateFileNamesByLibraryID: duplicateNames)
    }
}
