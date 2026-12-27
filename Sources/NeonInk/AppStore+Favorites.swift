import Foundation
import NeonInkCore
import NeonInkKit

extension AppStore {
    private func favoriteIdentity(_ id: DocumentID, among eligible: Set<DocumentID>? = nil) -> DocumentFavorite? {
        guard let library = library(for: id.libraryID), !offlineLibraryIDs.contains(id.libraryID),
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
    func reconcileFavorites(_ snapshot: LibrarySnapshot, library: LibraryRecord, renamed: [DocumentID: DocumentID]) {
        guard !favorites.isEmpty else { return }
        // Build from the old keys so a swap or an overwritten destination
        // cannot remove a marker already moved during this pass.
        var next = favorites.filter { $0.key.libraryID != library.id }
        for (id, favorite) in favorites where id.libraryID == library.id {
            guard library.rootIdentity?.matches(favorite.root) == true else { continue }
            if let moved = favorite.movedAt, moved > snapshot.scanStartedAt {
                next[id] = favorite
                continue
            }
            if LibraryFileSystem.isPathExcluded(relativePath: id.relativePath, exclusions: library.exclusions) {
                next[id] = favorite
                continue
            }
            let target = renamed[id] ?? id
            guard var identity = DocumentFavorite(target, library: library, snapshot: snapshot) else {
                if snapshot.isAwaitingContent(target) || snapshot.isInsideUnlistedFolder(target) { next[target] = favorite }
                continue
            }
            if favorite.matches(identity) || (target == id && favorite.isCloudTransition(to: identity)) ||
                favorite.afterSaves(in: library.id).matches(identity.afterSaves(in: library.id)) {
                identity.movedAt = favorite.movedAt
                next[target] = identity
            }
        }
        if next != favorites { favorites = next }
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
