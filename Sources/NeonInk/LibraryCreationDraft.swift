import NeonInkCore
import SwiftUI
import Synchronization

/// A write prepared on the main actor can be revoked while it waits for disk
/// access. The worker checks the captured root again just before publishing.
final class LibraryCreationPermit: Sendable {
    let library: LibraryRecord
    private let revoked = Mutex(false)

    init(_ library: LibraryRecord) {
        self.library = library
    }

    var isRevoked: Bool { revoked.withLock { $0 } }

    func revoke() {
        revoked.withLock { $0 = true }
    }

    func authorize() throws -> LibraryRecord {
        guard !isRevoked else { throw DocumentWriteError.libraryUnavailable(libraryID: library.id) }
        return library
    }
}

@MainActor @Observable
final class FolderCreationDraft: Identifiable {
    let id = UUID()
    let directory: String
    let permit: LibraryCreationPermit
    var library: LibraryRecord { permit.library }
    var name = "New Folder" {
        didSet {
            if name != oldValue, !permit.isRevoked { error = folderNameError }
        }
    }

    var folderNameError: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a folder name." }
        if name.unicodeScalars.contains("/") || name.unicodeScalars.contains(":") { return "Choose a name without / or :." }
        return nil
    }

    var error: String?
    var submitting = false

    init(library: LibraryRecord, directory: String) {
        permit = LibraryCreationPermit(library)
        self.directory = directory
    }

    func validate(_ libraries: [LibraryRecord]) {
        guard let current = libraries.first(where: { $0.id == library.id }),
              current.rootIdentity == library.rootIdentity, current.rootPath == library.rootPath,
              current.exclusions == library.exclusions else {
            permit.revoke()
            error = "Library changed. Cancel and choose a destination again."
            return
        }
    }
}

extension AppStore {
    var creationLibraries: [LibraryRecord] {
        libraries.filter { !offlineLibraryIDs.contains($0.id) && $0.rootIdentity != nil }
    }

    var canBeginCreation: Bool {
        let id = documentScope.libraryID
        return creationLibraries.contains { id == nil || $0.id == id }
    }

    func beginCreation(_ kind: LibraryCreation, at destination: SidebarSelection? = nil) {
        guard creation == nil, !organizingItem else { return }
        if kind == .note {
            beginNote(at: destination)
            return
        }
        let selection = destination ?? documentScope
        if selection.libraryID == nil, libraries.count > 1 {
            choosingFolderParent = true
            return
        }
        let choices = creationLibraries
        guard let library = choices.first(where: { selection.libraryID == nil || $0.id == selection.libraryID }) else { return }
        // A late first scan must not move focus from the name field into the list filter.
        focusFirstResultIn = nil
        invalidateItemFocus()
        isDistractionFree = false
        let draft = FolderCreationDraft(library: library, directory: selection.folderPath ?? "")
        if let snapshot = latestSnapshotsByLibrary[library.id] {
            let base = draft.name
            var number = 2
            let prefix = draft.directory.isEmpty ? "" : draft.directory + "/"
            while true {
                let path = prefix + draft.name
                if !snapshot.folders.contains(path), snapshot.documents[DocumentID(libraryID: library.id, relativePath: path)] == nil { break }
                draft.name = "\(base) \(number)"
                number += 1
            }
        }
        expandDestination(libraryID: library.id, directory: draft.directory)
        creation = draft
        noteDrafts.active?.editingPath = false
    }

    func cancelFolderCreation() {
        guard let creation, !creation.submitting else { return }
        self.creation = nil
        noteDrafts.active?.focus()
    }

    func expandDestination(libraryID: UUID, directory: String) {
        expandedLibraryIDs.insert(libraryID)
        var prefix = ""
        for part in directory.unicodeScalars.split(separator: "/") {
            prefix += (prefix.isEmpty ? "" : "/") + String(part)
            expandedFolderIDs.insert("\(libraryID.uuidString)::\(prefix)")
        }
    }

    func submitCreation() async {
        guard let draft = creation, !draft.submitting else { return }
        if let error = draft.folderNameError {
            draft.error = error
            return
        }
        draft.submitting = true
        defer { draft.submitting = false }
        let library = draft.library
        let directory = draft.directory
        let permit = draft.permit
        do {
            let path = try await Task.detached(priority: .userInitiated) { [name = draft.name, stateURL = persistence.fileURL] in
                try LibraryCreation.folder.create(name: name, in: directory, library: library, stateURL: stateURL) {
                    try permit.authorize()
                }
            }.value
            creation = nil
            guard !permit.isRevoked else { return }
            expandDestination(libraryID: library.id, directory: directory)
            if let note = noteDrafts.active {
                let id = DocumentID(libraryID: library.id, relativePath: path)
                itemFeedback.pendingHighlight = LibraryTarget(id: id, folder: true)
                note.focus()
            } else {
                listFilterQuery = ""
                selectSidebar(.folder(libraryID: library.id, relativePath: path))
                itemFeedback.pendingFolderSelection = DocumentID(libraryID: library.id, relativePath: path)
            }
            // A watcher may already have indexed the new folder, in which
            // case the redundant scan below won't deliver another snapshot.
            finishItemFeedback(library.id)
            scanLibrary(id: library.id, forceFullHash: false)
        } catch DocumentWriteError.conflict, DocumentWriteError.ioFailure(_, EEXIST), DocumentWriteError.invalidFileType {
            draft.error = "That name is taken. Choose another name."
        } catch DocumentWriteError.invalidPath(let reason) {
            draft.error = reason
        } catch DocumentWriteError.excludedPath {
            draft.error = "Choose a name outside hidden folders, packages and library exclusions."
        } catch {
            draft.error = "Couldn’t create here. Check the folder and your write access."
        }
    }
}
