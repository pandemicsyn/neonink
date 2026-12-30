import AppKit
import NeonInkCore
import NeonInkKit
import Observation

/// The title is a one-time rename of an existing file. The Markdown body
/// belongs to the ordinary editor session from the first keystroke.
@MainActor @Observable
final class NewNoteTitle {
    let id: DocumentID
    var identity: FilesystemIdentity
    var revision: String
    var name: String {
        didSet { if name != oldValue { error = nil } }
    }

    var error: String?
    var submitting = false
    var allowsLinkReview = true
    weak var linkReview: NSPanel?

    var proposedName: String? {
        var stem = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if DocumentFormat.from(fileExtension: (stem as NSString).pathExtension) == .markdown {
            stem = (stem as NSString).deletingPathExtension
        }
        return stem.isEmpty || stem + ".md" == id.fileName ? nil : stem
    }

    init(id: DocumentID, identity: FilesystemIdentity, revision: String) {
        self.id = id
        self.identity = identity
        self.revision = revision
        name = (id.fileName as NSString).deletingPathExtension
    }
}

extension AppStore {
    func submitNewNoteTitle(_ title: NewNoteTitle) {
        guard newNoteTitle === title, currentDocumentID == title.id, !title.submitting else { return }
        guard let stem = title.proposedName else {
            newNoteTitle = nil
            return
        }
        title.name = stem
        organize(title.id, action: .move, directory: title.id.directoryPath, rename: true, initialTitle: title)
    }

    /// Keyboard navigation can unmount the title field before it loses focus.
    func finishNewNoteTitle(closing: Bool = false) async {
        let title = newNoteTitle
        // Closing the workspace must not wait on a link decision. Ordinary
        // titles still commit, but leave the file in place if review is needed.
        if closing, let title {
            title.allowsLinkReview = false
            if let sheet = title.linkReview { sheet.sheetParent?.endSheet(sheet, returnCode: .cancel) }
        }
        defer { if closing { title?.allowsLinkReview = true } }
        if let title, title.error == nil { submitNewNoteTitle(title) }
        await sourceEditor.session.pendingFileMove?.value
        if let title, let error = title.error {
            showBanner("Kept “\(title.id.fileName)”.", detail: error, kind: .warning)
        }
    }

    /// A create or atomic save can finish before the change event reaches
    /// the main actor. Use the same gate as other file operations, but only
    /// for the changed file identity the title field is waiting on.
    func trackNewNoteScan(_ result: Result<LibraryScanOutcome, LibraryScanError>) {
        guard let title = newNoteTitle, case .success(let outcome) = result,
              let scanned = outcome.snapshot.documents[title.id],
              scanned.filesystemIdentity == title.identity, scanned.revision == title.revision else { return }
        let library = title.id.libraryID
        let current = latestSnapshotsByLibrary[library]
        guard (current?.capturedAt ?? .distantPast) < outcome.snapshot.capturedAt,
              current?.documents[title.id]?.filesystemIdentity != title.identity
              || current?.documents[title.id]?.revision != title.revision else { return }
        pendingItemScans[library] = outcome.snapshot
    }

    /// A scan finishes on the monitor actor before the workspace applies its
    /// result. Let our own create, autosave or rename reach the editor first.
    func settleNewNoteChanges(_ id: DocumentID) async {
        let library = id.libraryID
        let applied = Task {
            let states = Observations {
                self.applyingItemScans[library, default: 0] == 0 && self.pendingItemScans[library] == nil
                    && !self.pendingEditorSaves.keys.contains { $0.libraryID == library } && !self.sourceEditor.session.saveState.isSaving
            }
            for await ready in states where ready { break }
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            applied.cancel()
        }
        await applied.value
        timeout.cancel()
    }

    func noteDestination(for destination: SidebarSelection?) -> NoteLocation? {
        let scope = destination ?? documentScope
        if case .collection(let id) = scope, let libraryID = savedSearches.first(where: { $0.id == id })?.scope.libraryID {
            guard let library = creationLibraries.first(where: { $0.id == libraryID }) else { return nil }
            let directory = currentDocumentID.flatMap { $0.libraryID == libraryID ? $0.directoryPath : nil }
            return NoteLocation(library, directory ?? "")
        }
        if let id = scope.libraryID, let library = library(for: id) {
            guard !library.isSample || destination != nil else { return nil }
            return NoteLocation(library, scope.folderPath ?? "")
        }
        if let id = currentDocumentID, let library = library(for: id.libraryID), !library.isSample {
            return NoteLocation(library, id.directoryPath)
        }
        guard personalLibraries.count == 1, let library = personalLibraries.first else { return nil }
        return NoteLocation(library)
    }

    func beginNote(at destination: SidebarSelection?) {
        guard let location = noteDestination(for: destination) else {
            if creationLibraries.isEmpty {
                showBanner("Add a library or reconnect one to create a note.", kind: .warning)
            } else {
                choosingLibraryFor = .note
            }
            return
        }
        guard let library = creationLibraries.first(where: location.matches) else {
            showBanner(NoteDrafts.unavailableFolderMessage(for: location, libraries: libraries, offline: offlineLibraryIDs), kind: .warning)
            return
        }
        cancelPendingOpen()
        leaveItemContext()
        focusFirstResultIn = nil
        let permit = LibraryCreationPermit(library)
        newNotePermit = permit
        newNoteTask = Task {
            defer {
                if newNotePermit === permit { newNotePermit = nil }
            }
            do {
                await finishNewNoteTitle()
                guard !permit.isRevoked else { return }
                let file = try await createUntitled(in: location.directory, permit: permit)
                usage.record([.notes: 1])
                guard !permit.isRevoked else { return }
                newNotePermit = nil
                let id = DocumentID(libraryID: library.id, relativePath: file.path)
                if let identity = file.filesystemIdentity {
                    newNoteTitle = NewNoteTitle(id: id, identity: identity, revision: file.revision)
                }
                expandDestination(libraryID: library.id, directory: location.directory)
                if selectedSidebar != .allLibraries {
                    selectedSidebar = location.directory.isEmpty ? .library(library.id) : .folder(libraryID: library.id, relativePath: location.directory)
                }
                listFilterQuery = ""
                openDocument(id, navigation: NavigationEntry(documentID: id, anchor: nil, mode: .live))
                scanLibrary(id: library.id, forceFullHash: false)
            } catch {
                guard !permit.isRevoked else { return }
                let message = switch error {
                case ItemOperationError.unavailable:
                    "We couldn’t check for unsaved changes or reviews. Try again when they’re available."
                case DocumentWriteError.excludedPath:
                    LibraryCreationMessage.excludedPath(directory: location.directory, library: library, kind: .note).message
                case DocumentWriteError.invalidPath:
                    LibraryCreationMessage.invalidPath(name: "Untitled", directory: location.directory, kind: .note)
                default:
                    NoteDrafts.probeFailureMessage(error: error, location: location, libraries: libraries, offline: offlineLibraryIDs)
                }
                showBanner("Couldn’t create a note.", detail: message, kind: .warning)
            }
        }
    }

    private func createUntitled(in directory: String, permit: LibraryCreationPermit) async throws -> DocumentWriteResult {
        let library = permit.library
        let inventory = try await Task.detached(priority: .userInitiated) {
            try LibraryCreation.existingNames(in: directory, library: library)
        }.value
        // Never reuse a missing file's private history. The exclusive create
        // below also protects against another writer taking the name mid-scan.
        var number = 0
        while true {
            let name = number == 0 ? "Untitled.md" : "Untitled \(number).md"
            number += 1
            guard !inventory.names.contains(name.lowercased()) else { continue }
            let path = directory.isEmpty ? name : directory + "/" + name
            let target = DocumentID(libraryID: library.id, relativePath: path)
            _ = try permit.authorize()
            if try await hasNoteHistory(target, library: library) { continue }
            do {
                return try await Task.detached(priority: .userInitiated) { [state = persistence.fileURL] in
                    try LibraryCreation.writeNote(path: path, markdown: "", library: library, stateURL: state, expectedParent: inventory.identity) {
                        try permit.authorize()
                    }
                }.value
            } catch DocumentWriteError.conflict(let conflict) where conflict.reason == .alreadyExists {
                continue
            } catch DocumentWriteError.ioFailure(_, EEXIST) {
                continue
            }
        }
    }
}
