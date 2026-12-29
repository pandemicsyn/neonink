import Accessibility
import AppKit
import NeonInkCore
import NeonInkKit

extension AppStore {
    var canCollect: Bool {
        collectDraft == nil && creation == nil && !organizingItem && !creationLibraries.isEmpty &&
            choosingLibraryFor == nil && newNotePermit == nil && !showsVaultImport && !showsBearImport && !showsKeyboardHelp &&
            !showsTagBrowser && !isQuickOpenPresented && !isDocumentChangesPresented &&
            linkSheet == nil && activeSTLPreview == nil && exclusionsEditorLibrary == nil &&
            sharingEditorLibrary == nil && noteDrafts.launchNotice == nil && itemReaderWindow?.attachedSheet == nil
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

    /// Research results belong to the library that authorized the search.
    func presentCollect(source: ResearchSource, libraryID: UUID) {
        guard canCollect, let library = creationLibraries.first(where: { $0.id == libraryID }) else { return }
        presentCollect(url: source.url)
        guard let draft = collectDraft else { return }
        if draft.location?.library.id != libraryID { draft.choose(NoteLocation(library)) }
        draft.reusePreview(source, libraryID: libraryID)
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
        } catch {
            draft.error = "We couldn’t check this name for earlier notes. Try again before saving."
            return
        }
        do {
            try await Task.detached(priority: .userInitiated) { [state = persistence.fileURL] in
                _ = try LibraryCreation.note.create(name: filename, in: location.directory, library: library, stateURL: state, markdown: text, expectedParent: parent) {
                    try permit.authorize()
                }
            }.value
            finishCollect(draft, location: location, filename: filename, permit: permit)
        } catch DocumentWriteError.ioFailure(_, ESTALE), DocumentWriteError.rootIdentityChanged {
            draft.invalidateFolder("This folder changed. Check where to save your note and choose the folder again.")
        } catch DocumentWriteError.fileNotFound {
            draft.invalidateFolder("We can’t reach this folder. Choose another folder.")
        } catch DocumentWriteError.libraryUnavailable {
            draft.invalidateFolder(NoteDrafts.unavailableFolderMessage(for: location, libraries: libraries, offline: offlineLibraryIDs))
        } catch DocumentWriteError.conflict, DocumentWriteError.ioFailure(_, EEXIST), DocumentWriteError.invalidFileType {
            draft.error = "That name is taken. Change the title or folder."
        } catch DocumentWriteError.invalidPath {
            draft.error = LibraryCreationMessage.invalidPath(name: filename, directory: location.directory, kind: .note)
        } catch DocumentWriteError.excludedPath {
            draft.error = LibraryCreationMessage.excludedPath(directory: location.directory, library: library, kind: .note).message
        } catch {
            draft.error = "We couldn’t save this note. Check that you can add files to this folder in Finder."
        }
    }

    /// Publication is final even if access changes before the main actor resumes.
    func finishCollect(_ draft: CollectDraft, location: NoteLocation, filename: String, permit: LibraryCreationPermit) {
        usage.record([.articles: 1])
        let shouldScan = !permit.isRevoked
        if collectDraft === draft { collectDraft = nil }
        if shouldScan { scanLibrary(id: location.library.id, forceFullHash: false) }
        let message = "Saved \(filename) in \(notePath(location))."
        showBanner(message)
        AccessibilityNotification.Announcement(message).post()
    }
}
