import Foundation
import NeonInkCore

extension AppStore {
    /// Bind only to an indexed Markdown file whose current identity agrees
    /// with the scan. No absolute library path goes into the command.
    func savedCommandDestination(for id: DocumentID) -> SavedCommandDestination? {
        guard let library = library(for: id.libraryID), !library.isSample, !offlineLibraryIDs.contains(id.libraryID),
              let registered = library.rootIdentity,
              let snapshot = latestSnapshotsByLibrary[id.libraryID],
              let document = snapshot.documents[id], document.item.format == .markdown,
              !document.item.isCloudOnly, let file = document.filesystemIdentity,
              !SearchExclusions.isExcluded(relativePath: id.relativePath, in: library),
              let live = LibraryRootIdentity.capture(at: library.rootURL), registered.matches(live),
              snapshot.scannedRootIdentity == live.filesystemIdentity,
              file.systemNumber == live.systemNumber,
              let url = LibraryFileSystem.resolveDocumentURL(for: id, in: library),
              url.path == LibraryFileSystem.canonicalDirectoryURL(for: library.rootURL).appendingPathComponent(id.relativePath).path,
              LibraryFileSystem.fileIdentity(of: url) == file
        else { return nil }
        return .chosen(id, root: live, fileNumber: file.fileNumber)
    }

    /// A preview check, in addition to the editor's revision and permission checks.
    func matchesSavedDestination(_ destination: SavedCommandDestination) -> Bool {
        guard case .chosen(let id, let root, let number) = destination else { return true }
        guard case .chosen(_, let live, let current) = savedCommandDestination(for: id) else { return false }
        return root.matches(live) && number == current
    }
}
