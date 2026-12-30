import Foundation
import NeonInkCore
import NeonInkKit
import os

/// A chosen note is pinned by its file number, and each save replaces the file.
/// Follow the pin only through a write Neon Ink committed itself. Anything
/// unproven leaves the pin alone, so the command asks for the note again.
extension AppStore {
    func followSavedDestinations(_ completion: MarkdownEditorSaveCompletion) {
        let id = completion.documentID
        let write = completion.writeResult
        // Runs on every save. Compare values in memory before touching the disk.
        guard let old = write.replacedIdentity, let new = write.filesystemIdentity, old != new else { return }
        let pins = Set(savedCommands.commands.map(\.destination)).filter {
            guard case .chosen(let pinned, _, old.fileNumber) = $0 else { return false }
            return pinned.libraryID == id.libraryID && pinned.relativePath.utf8.elementsEqual(id.relativePath.utf8)
        }
        guard !pins.isEmpty else { return }

        guard write.applied, !write.preview, write.libraryID == id.libraryID,
              write.path.utf8.elementsEqual(id.relativePath.utf8),
              let library = library(for: id.libraryID), let registered = library.rootIdentity,
              let live = LibraryRootIdentity.capture(at: library.rootURL), registered.matches(live),
              old.systemNumber == live.systemNumber, new.systemNumber == live.systemNumber else { return }

        var replacements: [SavedCommandDestination: SavedCommandDestination] = [:]
        for pin in pins {
            guard case .chosen(let pinned, let root, _) = pin, root.matches(live) else { continue }
            replacements[pin] = .chosen(pinned, root: root, fileNumber: new.fileNumber)
        }
        updateSavedDestinations(replacements)
    }

    /// Agent edits, tag renames and link repairs have no editor completion.
    /// Only an accepted catalog can confirm the final identity after coalesced saves.
    func followSavedDestinations(in snapshot: LibrarySnapshot, library: LibraryRecord) {
        guard snapshot.libraryID == library.id, let registered = library.rootIdentity,
              let scanned = snapshot.scannedRootIdentity, scanned == registered.filesystemIdentity else { return }
        var replacements: [SavedCommandDestination: SavedCommandDestination] = [:]
        for pin in Set(savedCommands.commands.map(\.destination)) {
            guard case .chosen(let id, let root, let number) = pin, id.libraryID == library.id, root.matches(registered),
                  let document = snapshot.documents[id], document.item.format == .markdown, !document.item.isCloudOnly,
                  document.item.relativePath.utf8.elementsEqual(id.relativePath.utf8),
                  let file = document.filesystemIdentity, file.fileNumber != number,
                  DocumentReplacement.confirms(
                      id, root: registered, from: .init(systemNumber: scanned.systemNumber, fileNumber: number), to: file
                  )
            else { continue }
            replacements[pin] = .chosen(id, root: root, fileNumber: file.fileNumber)
        }
        updateSavedDestinations(replacements)
    }

    private func updateSavedDestinations(_ replacements: [SavedCommandDestination: SavedCommandDestination]) {
        guard !replacements.isEmpty else { return }
        do {
            try savedCommands.replaceDestinations(replacements)
        } catch {
            // The note is already saved. Keep the old pin, which no longer matches.
            Logger(subsystem: "NeonInk", category: "SavedCommands")
                .error("Couldn’t update a chosen note after saving: \(error.localizedDescription, privacy: .private)")
        }
    }
}
