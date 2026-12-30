import NeonInkCore
import SwiftUI
import Synchronization

enum LibraryCreationMessage {
    static func nameError(_ name: String, kind: LibraryCreation) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return kind == .folder ? "Enter a folder name." : "Type a name or choose Use First Line."
        }
        let scalar = trimmed.unicodeScalars
        if scalar.contains("/") || scalar.contains(":") {
            return scalar.contains("\\") ? "Leave out slashes, backslashes, and colons." : "Leave out slashes and colons."
        }
        if scalar.contains("\\") { return "Leave out backslashes." }
        if scalar.first == "." { return "Leave off the period at the start." }
        if scalar.contains(where: { $0.value <= 0x1F || $0.value == 0x7F }) {
            return "That name has unsupported characters. Try another name."
        }
        let leaf = kind == .note ? NoteBuffer.filename(trimmed) : trimmed
        guard leaf.utf8.count <= LibraryCreation.maximumNameBytes else {
            return kind == .folder ? "That name is too long. Try a shorter one." : "That file name is too long. Try a shorter one."
        }
        return nil
    }

    static func invalidPath(name: String, directory: String, kind: LibraryCreation) -> String {
        if let error = nameError(name, kind: kind) { return error }
        let leaf = kind == .note ? NoteBuffer.filename(name) : name.trimmingCharacters(in: .whitespacesAndNewlines)
        if LibraryCreation.pathIsTooLong(directory: directory, leaf: leaf) {
            return kind == .folder
                ? "This folder path is too long. Cancel, then create the folder closer to the top of the library."
                : "This folder path is too long. Choose a folder closer to the top of the library."
        }
        return kind == .folder ? "Try another folder name." : "Try another file name."
    }

    static func excludedPath(directory: String, library: LibraryRecord, kind: LibraryCreation) -> (skippedFolder: Bool, message: String) {
        if LibraryCreation.skipsFolder(directory, in: library) {
            return (true, "Neon Ink skips this folder. Choose another one.")
        }
        return (false, kind == .folder
            ? "Neon Ink skips folders with this name. Try another name."
            : "Neon Ink skips files with this name. Try another name.")
    }
}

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
        LibraryCreationMessage.nameError(name, kind: .folder)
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
            error = "This library changed. Cancel, then choose New Folder again where you want it."
            return
        }
    }
}

extension AppStore {
    var creationLibraries: [LibraryRecord] {
        personalLibraries.filter { !offlineLibraryIDs.contains($0.id) && $0.rootIdentity != nil }
    }

    var canBeginCreation: Bool {
        guard welcomeFlow.setupLibraryID == nil else { return false }
        let id = documentScope.libraryID
        return creationLibraries.contains { id == nil || $0.id == id }
    }

    func beginCreation(_ kind: LibraryCreation, at destination: SidebarSelection? = nil) {
        guard welcomeFlow.setupLibraryID == nil, collectDraft == nil, creation == nil, !organizingItem, choosingLibraryFor == nil else { return }
        if kind == .note {
            beginNote(at: destination)
            return
        }
        let selection = destination ?? documentScope
        if selection.libraryID == nil, personalLibraries.count > 1 {
            choosingLibraryFor = .folder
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
        } catch DocumentWriteError.invalidPath {
            draft.error = LibraryCreationMessage.invalidPath(name: draft.name, directory: directory, kind: .folder)
        } catch DocumentWriteError.excludedPath {
            draft.error = LibraryCreationMessage.excludedPath(directory: directory, library: library, kind: .folder).message
        } catch DocumentWriteError.libraryUnavailable, DocumentWriteError.rootIdentityChanged {
            draft.error = "This library changed. Cancel, then choose New Folder again where you want it."
        } catch {
            draft.error = "We couldn’t create this folder. Check that you can add files here in Finder."
        }
    }
}
