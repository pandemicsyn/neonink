import Foundation

/// Private workspace metadata. Never put this on a LibraryRecord or DocumentItem
/// (both catalogs are also consumed outside the reader).
package struct DocumentFavorite: Codable, Equatable, Sendable {
    package let root: LibraryRootIdentity
    private var fileNumber: UInt64
    private var device: UInt64
    private var generation: UInt32?
    package var movedAt: Date?
    private let placeholder: CloudFileIdentity?

    package init?(_ id: DocumentID, library: LibraryRecord, snapshot: LibrarySnapshot) {
        guard let root = library.rootIdentity, id.libraryID == library.id, snapshot.libraryID == library.id else { return nil }
        // The root guard verified the live volume. A remount can change st_dev.
        if let scanned = snapshot.scannedRootIdentity {
            guard scanned.fileNumber == root.fileNumber else { return nil }
        } else if snapshot.rootPath != library.rootPath { return nil }
        self.root = root
        if let file = snapshot.documents[id]?.filesystemIdentity {
            fileNumber = file.fileNumber
            device = file.systemNumber
            generation = snapshot.documents[id]?.fileVersion?.inodeGeneration
            placeholder = nil
        } else if snapshot.cloudDocuments[id] != nil, let cloud = snapshot.pendingPaths[id.relativePath]?.identity {
            device = cloud.filesystemIdentity.systemNumber
            fileNumber = cloud.inode
            placeholder = cloud
        } else { return nil }
    }

    package func afterSaves(in libraryID: UUID) -> Self {
        let file = FilesystemIdentity(systemNumber: device, fileNumber: fileNumber)
        let latest = DocumentReplacement.latest(libraryID: libraryID, file: file)
        guard latest != file else { return self }
        var updated = self
        updated.fileNumber = latest.fileNumber
        updated.device = latest.systemNumber
        updated.generation = nil
        return updated
    }

    package func matches(_ other: Self) -> Bool {
        guard root.matches(other.root), fileNumber == other.fileNumber else { return false }
        if let generation, let next = other.generation, generation != next { return false }
        if let placeholder, let next = other.placeholder {
            return placeholder.created == next.created && placeholder.nanoseconds == next.nanoseconds
        }
        return true
    }
}
