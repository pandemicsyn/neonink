import Foundation
import NeonInkCore
import NeonInkKit

extension AppStore {
    private func favoriteIdentity(_ id: DocumentID, among eligible: Set<DocumentID>? = nil) -> DocumentFavorite? {
        guard let library = library(for: id.libraryID), !library.isSample, !offlineLibraryIDs.contains(id.libraryID),
              blockedMismatchedRootByLibrary[id.libraryID] == nil,
              eligible?.contains(id) ?? !LibraryFileSystem.isPathExcluded(relativePath: id.relativePath, exclusions: library.exclusions),
              let snapshot = latestSnapshotsByLibrary[id.libraryID] else { return nil }
        return DocumentFavorite(id, library: library, snapshot: snapshot)
    }

    func isFavorite(_ id: DocumentID) -> Bool {
        isFavorite(id, among: nil)
    }

    /// A collection has already applied exclusions to its eligible documents.
    /// A star must still refer to the same file in the current snapshot.
    func isFavorite(_ id: DocumentID, among eligible: Set<DocumentID>?) -> Bool {
        guard let favorite = favorites[id], let identity = favoriteIdentity(id, among: eligible) else { return false }
        return favorite.matches(identity)
    }

    var activeFavoriteTarget: DocumentID? {
        guard noteDrafts.active == nil, !isPresentingWhatsNew, let id = currentDocumentID,
              loadedDocument?.id == id, canToggleFavorite(id) else { return nil }
        return id
    }

    func canToggleFavorite(_ id: DocumentID) -> Bool {
        !organizingItem && favoriteIdentity(id) != nil
    }

    func toggleFavorite(_ id: DocumentID) {
        guard !organizingItem, let identity = favoriteIdentity(id) else { return }
        let removing = favorites[id]?.matches(identity) == true
        favorites[id] = removing ? nil : identity
        if removing, documentScope == .favorites, focusedLibraryItem == LibraryTarget(id: id, folder: false) {
            invalidateItemFocus()
        }
        scheduleSave()
    }

    /// A copy can have identical bytes. A new file ID requires either a
    /// confirmed save or an iCloud placeholder transition at the same path.
    @discardableResult
    func reconcileFavorites(_ snapshot: LibrarySnapshot, library: LibraryRecord, renamed: [DocumentID: DocumentID],
                            replacementIDs: Set<DocumentID>? = nil) -> Bool {
        guard !favorites.isEmpty else { return false }
        func updated(_ favorite: DocumentFavorite, at id: DocumentID) -> (DocumentID, DocumentFavorite)? {
            guard library.rootIdentity?.matches(favorite.root) == true else { return nil }
            if let moved = favorite.movedAt, moved > snapshot.scanStartedAt { return (id, favorite) }
            if LibraryFileSystem.isPathExcluded(relativePath: id.relativePath, exclusions: library.exclusions) { return (id, favorite) }
            let target = renamed[id] ?? id
            guard var identity = DocumentFavorite(target, library: library, snapshot: snapshot) else {
                return snapshot.isAwaitingContent(target) || snapshot.isInsideUnlistedFolder(target) ? (target, favorite) : nil
            }
            guard favorite.matches(identity) || (target == id && favorite.isCloudTransition(to: identity)) ||
                favorite.afterSaves(in: library.id).matches(identity.afterSaves(in: library.id)) else { return nil }
            identity.movedAt = favorite.movedAt
            return (target, identity)
        }
        if let replacementIDs {
            var changed = false
            for id in replacementIDs {
                guard let favorite = favorites[id] else { continue }
                let next = updated(favorite, at: id)?.1
                if next != favorite {
                    favorites[id] = next
                    changed = true
                }
            }
            return changed
        }
        // Build from the old keys so a swap or an overwritten destination
        // cannot remove a marker already moved during this pass.
        var next = favorites.filter { $0.key.libraryID != library.id }
        for (id, favorite) in favorites where id.libraryID == library.id {
            if let (target, identity) = updated(favorite, at: id) { next[target] = identity }
        }
        guard next != favorites else { return false }
        favorites = next
        return true
    }

    func remapFavorites(_ plan: LibraryItemPlan, recovery: TrashRecovery?) {
        guard plan.action != .copy else { return }
        let paths = Set(plan.paths)
        let mapping = plan.mapping
        if plan.action == .trash { trashedFavorites = recovery?.favorites ?? [:] }
        for (id, favorite) in favorites where id.libraryID == plan.library.id && paths.contains(id.relativePath) {
            favorites[id] = nil
            if let path = mapping[id.relativePath] {
                var moved = favorite
                moved.movedAt = Date()
                favorites[DocumentID(libraryID: id.libraryID, relativePath: path)] = moved
            }
        }
        scheduleSave()
    }

    func discardFavorites(in libraryID: UUID) {
        favorites = favorites.filter { $0.key.libraryID != libraryID }
        trashedFavorites = trashedFavorites.filter { $0.key.libraryID != libraryID }
    }

    func restoreTrashedFavorites() {
        for (id, var favorite) in trashedFavorites where favorites[id] == nil {
            favorite.movedAt = Date()
            favorites[id] = favorite
        }
        trashedFavorites.removeAll()
        scheduleSave()
    }
}
