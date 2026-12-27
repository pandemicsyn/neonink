import Foundation
import NeonInkCore

public enum WorkspaceDocumentList {
    public static func documents(
        in selectedSidebar: SidebarSelection, filter listFilterQuery: String,
        libraries: [LibraryRecord], documentsByLibrary: [UUID: [DocumentItem]], favorites: Set<DocumentID> = [], collection: Set<DocumentID> = [],
        libraryLabels: [UUID: String] = [:]
    ) -> [DocumentItem] {
        let baseItems: [DocumentItem]
        switch selectedSidebar {
        case .allLibraries:
            baseItems = libraries.flatMap { documentsByLibrary[$0.id] ?? [] }
        case .collection:
            baseItems = libraries.flatMap { library in
                (documentsByLibrary[library.id] ?? []).filter { collection.contains($0.id) }
            }
        case .favorites:
            baseItems = libraries.flatMap { library in
                (documentsByLibrary[library.id] ?? []).filter { favorites.contains($0.id) }
            }
        case .library(let libID):
            baseItems = documentsByLibrary[libID] ?? []
        case .folder(let libID, let relPath):
            let prefix = relPath + "/"
            baseItems = (documentsByLibrary[libID] ?? []).filter { item in
                LibraryFileSystem.pathSuffix(item.relativePath, afterFolderPrefix: prefix) != nil
            }
        }

        let trimmedFilter = listFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmedFilter.isEmpty else { return baseItems }
        return baseItems.filter { item in
            item.fileName.lowercased().contains(trimmedFilter) ||
                item.relativePath.lowercased().contains(trimmedFilter) ||
                (libraryLabels[item.libraryID]?.lowercased().contains(trimmedFilter) ?? false) ||
                (libraries.first(where: { $0.id == item.libraryID })?.displayName.lowercased().contains(trimmedFilter) ?? false)
        }
    }

    public static func duplicateFileNames(in visibleDocuments: [DocumentItem]) -> Set<String> {
        var counts: [String: Int] = [:]
        for item in visibleDocuments {
            counts[item.fileName.lowercased(), default: 0] += 1
        }
        return Set(counts.filter { $0.value > 1 }.keys)
    }
}
