import Foundation
import NeonInkCore

/// A destination captured for one confirmation. Never infer a new folder or
/// choose a numbered filename if the approved destination becomes unavailable.
@MainActor
struct QuickOpenCreation {
    let libraryName: String
    let relativePath: String
    private let location: NoteLocation
    private let parent: FilesystemIdentity
    private let generation: UInt64
    private weak var workspace: AppStore?

    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }

        static let changed = Failure("This folder changed or isn’t available. Choose the destination again.")
        static let taken = Failure("That name is taken. Choose another file name.")
    }

    static func preview(_ location: NoteLocation, name: String, in store: AppStore) async throws -> Self {
        try await resolve(location, name: name, in: store, approved: false)
    }

    private static func resolve(_ location: NoteLocation, name: String, in store: AppStore, approved: Bool) async throws -> Self {
        try Task.checkCancellation()
        let generation = store.monitoringGeneration
        guard let library = store.creationLibraries.first(where: location.matches) else { throw Failure.changed }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure("Enter a file name.") }
        if let error = LibraryCreationMessage.nameError(name, kind: .note) { throw Failure(error) }
        let leaf = NoteBuffer.filename(name)
        let directory = location.directory
        let path = directory.isEmpty ? leaf : directory + "/" + leaf
        guard !LibraryCreation.pathIsTooLong(directory: directory, leaf: leaf) else {
            throw Failure(LibraryCreationMessage.invalidPath(name: name, directory: directory, kind: .note))
        }
        let id = DocumentID(libraryID: library.id, relativePath: path)
        let inventory: (identity: FilesystemIdentity, names: Set<String>)
        do {
            inventory = try await Task.detached(priority: .userInitiated) {
                guard !LibraryCreation.skipsFolder(directory, in: library),
                      !SearchExclusions.isExcluded(relativePath: path, in: library) else {
                    throw DocumentWriteError.excludedPath(path: path)
                }
                return try LibraryCreation.existingNames(in: directory, library: library)
            }.value
        } catch DocumentWriteError.excludedPath {
            throw Failure(LibraryCreationMessage.excludedPath(directory: directory, library: library, kind: .note).message)
        } catch {
            throw Failure(NoteDrafts.probeFailureMessage(error: error, location: location, libraries: store.libraries, offline: store.offlineLibraryIDs))
        }
        guard !inventory.names.contains(leaf.lowercased()) else { throw Failure.taken }
        let hasHistory: Bool
        do {
            guard !store.recoveringMoves.contains(id.libraryID), store.workspaceMoves[id.libraryID]?.hasHandoff != true else {
                throw ItemOperationError.unavailable
            }
            try await Task.detached(priority: .userInitiated) { [drafts = store.editorDraftStore] in
                try drafts.requireNoMoveDrafts(for: [id], in: id.libraryID) {
                    $0.libraryID == id.libraryID && $0.relativePath.lowercased() == id.relativePath.lowercased()
                }
            }.value
            if approved {
                hasHistory = try await store.hasNoteHistory(id, library: library)
            } else {
                hasHistory = try await hasPreviewHistory(id, in: store)
            }
        } catch {
            throw Failure("We couldn’t check for earlier notes with this name. Try again.")
        }
        try Task.checkCancellation()
        guard !hasHistory else { throw Failure("An earlier note used this name and still has history. Choose another name.") }
        guard store.monitoringGeneration == generation, store.creationLibraries.contains(where: location.matches) else { throw Failure.changed }
        return Self(libraryName: store.libraryLabel(for: library.id), relativePath: path, location: location,
                    parent: inventory.identity, generation: generation, workspace: store)
    }

    /// AppStore.hasNoteHistory can recover reading positions and migrate old
    /// editor drafts. Reserve those writes for explicit confirmation.
    private static func hasPreviewHistory(_ id: DocumentID, in store: AppStore) async throws -> Bool {
        await store.waitForNoteHistory()
        guard let library = store.library(for: id.libraryID), library.pendingReviewReset == nil,
              let revisions = store.revisionReviewStore, let inbox = store.reviewInboxStore else {
            throw ItemOperationError.unavailable
        }
        if store.currentDocumentID == id { return true }
        if try await store.readingPositions.contains(id) { return true }
        guard await !revisions.hasTrackedRecord(for: id), await inbox.documentState(for: id) == nil,
              try await store.privateNoteStore.notes(for: id).isEmpty,
              try await store.sharedCommentStore.threads(for: id).isEmpty else { return true }
        return false
    }

    @discardableResult
    func create(_ markdown: String, in store: AppStore) async throws -> DocumentID {
        try Task.checkCancellation()
        guard workspace === store, generation == store.monitoringGeneration,
              let library = store.creationLibraries.first(where: location.matches) else { throw Failure.changed }
        guard store.newNotePermit == nil, !store.organizingItem, store.pendingMove == nil,
              store.creation == nil, store.collectDraft == nil, !store.hasPendingReaderOpen else {
            throw Failure("Wait for the current action to finish, then try again.")
        }

        // Navigation and library removal revoke the permit. Workspace close
        // must also wait for a publication already in progress.
        let permit = LibraryCreationPermit(library)
        store.newNotePermit = permit
        let operation = Task {
            defer {
                if store.newNotePermit === permit { store.newNotePermit = nil }
            }
            let id = DocumentID(libraryID: library.id, relativePath: relativePath)
            let current = try await Self.resolve(location, name: id.fileName, in: store, approved: true)
            guard current.parent == parent, current.relativePath == relativePath, current.libraryName == libraryName,
                  !permit.isRevoked, !store.organizingItem, store.pendingMove == nil else { throw Failure.changed }
            do {
                _ = try await Task.detached(priority: .userInitiated) { [state = store.persistence.fileURL, relativePath, parent] in
                    try LibraryCreation.writeNote(path: relativePath, markdown: markdown, library: library,
                                                  stateURL: state, expectedParent: parent) {
                        try permit.authorize()
                    }
                }.value
            } catch DocumentWriteError.conflict, DocumentWriteError.ioFailure(_, EEXIST), DocumentWriteError.invalidFileType {
                throw Failure.taken
            } catch DocumentWriteError.rootIdentityChanged, DocumentWriteError.ioFailure(_, ESTALE), DocumentWriteError.libraryUnavailable {
                throw Failure.changed
            } catch {
                throw Failure("We couldn’t create this note. Check that you can add files to this folder in Finder.")
            }

            // Publication is final even if navigation raced its completion.
            store.usage.record([.notes: 1])
            guard generation == store.monitoringGeneration, store.creationLibraries.contains(where: location.matches) else { return id }
            store.scanLibrary(id: library.id, forceFullHash: false)
            guard !permit.isRevoked else { return id }
            store.newNotePermit = nil
            if store.noteDrafts.active != nil || store.newNoteTitle != nil || store.sourceEditor.needsDraftFlush ||
                store.sourceEditor.hasRecoverableDraft || store.sourceEditor.session.hasUnsavedChanges {
                store.showBanner("Saved \(relativePath) in \(libraryName).")
            } else {
                store.expandDestination(libraryID: library.id, directory: location.directory)
                store.listFilterQuery = ""
                store.openDocument(id)
            }
            return id
        }
        store.newNoteTask = Task { _ = await operation.result }
        return try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: {
            permit.revoke()
            operation.cancel()
        }
    }

    static func keepDraft(_ markdown: String, in store: AppStore) throws {
        try Task.checkCancellation()
        guard !markdown.isEmpty else { throw Failure("Add text before keeping an unsaved note.") }
        let drafts = store.noteDrafts
        let draft = NoteDraft(NoteBuffer(id: UUID(), requiresChoice: true, text: markdown))
        draft.owner = drafts
        drafts.items.insert(draft, at: 0)
        guard drafts.flush() else {
            drafts.items.removeAll { $0 === draft }
            throw Failure("We couldn’t keep a private copy. Copy the text before closing.")
        }
        store.showNote(draft)
    }
}
