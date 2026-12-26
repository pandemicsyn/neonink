import Foundation
import NeonInkCore

extension AppStore {
    var canCollect: Bool {
        collectDraft == nil && creation == nil && !organizingItem && !creationLibraries.isEmpty
    }

    func presentCollect(url: URL? = nil) {
        guard canCollect else { return }
        let scope = documentScope
        let location: NoteLocation?
        if let id = scope.libraryID, let library = creationLibraries.first(where: { $0.id == id }) {
            location = NoteLocation(library, scope.folderPath ?? "")
        } else if let id = currentDocumentID, let library = creationLibraries.first(where: { $0.id == id.libraryID }) {
            location = NoteLocation(library, id.directoryPath)
        } else {
            location = creationLibraries.count == 1 ? creationLibraries.first.map { NoteLocation($0) } : nil
        }
        collectDraft = CollectDraft(dependencies: collectDependencies, location: location, url: url)
    }

    func saveCollect(_ draft: CollectDraft) async {
        guard collectDraft === draft, let location = draft.location, let parent = draft.parent,
              let library = creationLibraries.first(where: location.matches), let text = draft.markdown else { return }
        let filename = draft.filename
        let target = DocumentID(libraryID: library.id, relativePath: location.directory.isEmpty ? filename : location.directory + "/" + filename)
        let permit = LibraryCreationPermit(library)
        draft.authorization = permit
        draft.error = nil
        defer { draft.authorization = nil }
        do {
            guard try await !hasNoteHistory(target, library: library) else {
                draft.error = "A note with this name has history here. Change the title or folder."
                return
            }
            try await Task.detached(priority: .userInitiated) { [state = persistence.fileURL] in
                _ = try LibraryCreation.note.create(name: filename, in: location.directory, library: library, stateURL: state, markdown: text, expectedParent: parent) {
                    try permit.authorize()
                }
            }.value
            guard !permit.isRevoked else { return }
            collectDraft = nil
            scanLibrary(id: library.id, forceFullHash: false)
            showBanner("Saved \(filename) in \(notePath(location)).")
        } catch DocumentWriteError.conflict, DocumentWriteError.ioFailure(_, EEXIST), DocumentWriteError.invalidFileType {
            draft.error = "That name is taken. Change the title or folder."
        } catch DocumentWriteError.invalidPath {
            draft.error = LibraryCreationMessage.invalidPath(name: filename, directory: location.directory, kind: .note)
        } catch DocumentWriteError.excludedPath {
            draft.error = LibraryCreationMessage.excludedPath(directory: location.directory, library: library, kind: .note).message
        } catch {
            draft.error = "We couldn’t save this note. Check the folder or choose another one."
        }
    }
}
