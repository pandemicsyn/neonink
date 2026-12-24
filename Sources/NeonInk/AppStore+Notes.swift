import AppKit
import NeonInkCore

extension AppStore {
    /// Browsing stays put underneath a draft. Its list, sidebar and commands
    /// follow the proposed destination until the writer leaves the editor.
    var documentScope: SidebarSelection {
        guard let draft = noteDrafts.active, noteDrafts.previousSidebar == selectedSidebar else { return selectedSidebar }
        guard let location = draft.buffer.location, let library = library(for: location.library.id),
              location.matches(library) else { return .allLibraries }
        return location.directory.isEmpty
            ? .library(library.id)
            : .folder(libraryID: library.id, relativePath: location.directory)
    }

    /// Only an explicit in-app move supplies a reliable path mapping. Preserve
    /// the captured parent identity so a replacement directory cannot receive a save.
    func remapNoteLocations(for library: LibraryRecord, paths: [String: String]) {
        func moved(_ location: NoteLocation) -> NoteLocation? {
            guard location.matches(library), let path = paths[location.directory] else { return nil }
            return NoteLocation(library, path)
        }
        for draft in noteDrafts.items where !draft.saving {
            guard let location = draft.buffer.location, let destination = moved(location) else { continue }
            locate(draft, at: destination, explicit: false)
        }
        noteDrafts.recent = noteDrafts.recent.map { moved($0) ?? $0 }
    }

    var needsWorkspaceDraftFlush: Bool {
        sourceEditor.needsDraftFlush || noteDrafts.needsFlush
    }

    var workspaceDraftFlushIsCurrent: Bool {
        !noteDrafts.needsFlush && !sourceEditor.session.needsFlushBeforeQuit
    }

    func flushWorkspaceDrafts() async -> Bool {
        let editorOK = await sourceEditor.flushPendingDraft()
        let notesOK = await noteDrafts.flushBeforeClosing()
        return editorOK && notesOK && workspaceDraftFlushIsCurrent
    }

    func validateNoteLocations() {
        noteDrafts.validate(libraries, offline: offlineLibraryIDs)
        if let draft = noteDrafts.active, draft.disconnected, !draft.saving,
           let location = draft.buffer.location, creationLibraries.contains(where: location.matches) {
            locate(draft, at: location, explicit: false)
        }
    }

    func beginNote(at destination: SidebarSelection?) {
        let scope = destination ?? documentScope
        var location: NoteLocation?
        if let id = scope.libraryID {
            location = library(for: id).map { NoteLocation($0, scope.folderPath ?? "") }
        } else if let id = currentDocumentID {
            location = creationLibraries.first { $0.id == id.libraryID }.map { NoteLocation($0, id.directoryPath) }
        } else if creationLibraries.count == 1, let only = creationLibraries.first {
            location = NoteLocation(only)
        }
        let draft = NoteDraft(NoteBuffer(id: UUID(), location: location))
        draft.owner = noteDrafts
        noteDrafts.items.insert(draft, at: 0)
        showNote(draft, inferParent: scope.libraryID == nil && currentDocumentID != nil)
        if scope.libraryID == nil, location == nil {
            suggestSoleRoot(for: draft, needsConfirmation: currentDocumentID != nil)
        }
    }

    private func suggestSoleRoot(for draft: NoteDraft, needsConfirmation: Bool) {
        let choices = creationLibraries.map { NoteLocation($0) }
        let token = draft.probeID
        draft.probe = Task {
            let roots = await Task.detached {
                choices.filter { (try? LibraryCreation.existingNames(in: "", library: $0.library, probeOnly: true)) != nil }
            }.value
            guard token == draft.probeID else { return }
            draft.probe = nil
            guard roots.count == 1, noteDrafts.active === draft, !draft.editingPath else { return }
            locate(draft, at: roots.first)
            draft.buffer.requiresChoice = needsConfirmation
        }
    }

    func showNote(_ draft: NoteDraft, inferParent: Bool = false) {
        cancelPendingOpen()
        if let previous = noteDrafts.active {
            if previous === draft { draft.focus(); return }
            previous.scrollOrigin = previous.editor?.enclosingScrollView?.contentView.bounds.origin
            previous.editingPath = false
            if previous.buffer.untouched && !previous.saving {
                noteDrafts.items.removeAll { $0 === previous }
            } else {
                noteDrafts.history.append(previous.id)
            }
        } else {
            let responder = NSApp?.keyWindow?.firstResponder
            if let field = responder as? NSTextView, field.isFieldEditor {
                noteDrafts.previousResponder = field.delegate as? NSResponder
            } else { noteDrafts.previousResponder = responder }
            noteDrafts.previousPane = middlePane
            noteDrafts.previousSidebar = selectedSidebar
        }
        sourceEditor.newNoteFocus = nil
        focusFirstResultIn = nil
        leaveItemContext()
        middlePane = .documents
        closeFind()
        closeWhatsNew()
        noteDrafts.active = draft
        if !draft.saving && draft.probe == nil { locate(draft, at: draft.buffer.location, explicit: false, inferParent: inferParent) }
    }

    func returnFromDraft() {
        let history = noteDrafts.history
        noteDrafts.park()
        if let id = history.last, let last = noteDrafts.items.first(where: { $0.id == id }) {
            noteDrafts.history = Array(history.dropLast())
            noteDrafts.active = last
            // A parked draft may have missed a reconnect or a parent replacement.
            locate(last, at: last.buffer.location, explicit: false)
            return
        }
        middlePane = noteDrafts.previousPane
        let responder = noteDrafts.previousResponder
        DispatchQueue.main.async { [weak self] in
            guard let self, noteDrafts.active == nil else { return }
            if let view = responder as? NSView, let window = view.window {
                window.makeFirstResponder(view)
            } else if let responder { NSApp?.keyWindow?.makeFirstResponder(responder) }
        }
    }

    func locate(_ draft: NoteDraft, at location: NoteLocation?, explicit: Bool = true, inferParent: Bool = false) {
        guard !draft.saving else { return }
        let token = UUID()
        draft.probeID = token
        draft.taken = []
        draft.nameError = nil
        draft.accessError = nil
        draft.disconnected = false
        draft.buffer.location = location
        if explicit {
            draft.buffer.parent = nil
            draft.buffer.requiresChoice = false
        }
        draft.probe = nil
        guard let location else { return }
        guard creationLibraries.contains(where: location.matches) else {
            draft.disconnected = true
            draft.accessError = "Folder unavailable. Reconnect or choose a folder."
            return
        }
        draft.probe = Task {
            let names = await Task.detached(priority: .userInitiated) {
                try? LibraryCreation.existingNames(in: location.directory, library: location.library)
            }.value
            guard token == draft.probeID else { return }
            draft.probe = nil
            guard let names else {
                if inferParent && !draft.disconnected && noteDrafts.active === draft {
                    draft.buffer.location = nil
                    suggestSoleRoot(for: draft, needsConfirmation: true)
                    return
                }
                draft.buffer.requiresChoice = true
                draft.accessError = "Folder changed or unavailable. Choose a folder to continue."
                return
            }
            let identity = LibraryRootIdentity(filesystemIdentity: names.identity,
                                               volumeUUID: location.library.rootIdentity?.volumeUUID)
            guard draft.buffer.parent?.matches(identity) != false else {
                draft.buffer.requiresChoice = true
                draft.accessError = "Folder changed or unavailable. Choose a folder to continue."
                return
            }
            draft.buffer.parent = identity
            draft.taken = names.names
            if noteDrafts.active === draft {
                expandDestination(libraryID: location.library.id, directory: location.directory)
            }
        }
    }

    private func hasNoteHistory(_ target: DocumentID, library: LibraryRecord) async throws -> Bool {
        await waitForNoteHistory()
        guard let revisionReviewStore, let reviewInboxStore else { throw ItemOperationError.unavailable }
        if library.readingPositions[target.relativePath] != nil || currentDocumentID == target { return true }
        guard case .missing = await editorDraftStore.loadResult(for: target),
              await !revisionReviewStore.hasTrackedRecord(for: target),
              await reviewInboxStore.documentState(for: target) == nil,
              try await privateNoteStore.notes(for: target).isEmpty,
              try await sharedCommentStore.threads(for: target).isEmpty else { return true }
        return false
    }

    func saveNote(_ draft: NoteDraft) async {
        let original = draft.filename
        let originalLocation = draft.buffer.location
        while let probe = draft.probe { await probe.value }
        guard noteDrafts.active === draft, !draft.saving, draft.editor?.hasMarkedText() != true else { return }
        guard !draft.buffer.requiresChoice, let location = draft.buffer.location, let parent = draft.buffer.parent, let library = creationLibraries.first(where: location.matches) else {
            draft.editingPath = true
            return
        }
        let name = draft.filename
        guard originalLocation == location else {
            draft.nameError = "Check the suggested folder and save again."
            return
        }
        guard original == name else {
            draft.nameError = "Filename changed to \(name). Save again to confirm."
            return
        }
        if !draft.buffer.name.isEmpty && (draft.buffer.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft.available != name) {
            draft.nameError = "Choose an unused filename."
            draft.editingPath = true
            return
        }
        let permit = LibraryCreationPermit(library)
        draft.authorization = permit
        draft.saving = true
        draft.accessError = nil
        draft.editingPath = false
        let text = draft.buffer.text
        noteDrafts.persist()
        defer { draft.saving = false; draft.authorization = nil }
        do {
            let target = DocumentID(libraryID: library.id, relativePath: location.directory.isEmpty ? name : location.directory + "/" + name)
            guard try await !hasNoteHistory(target, library: library) else {
                draft.taken.insert(name.lowercased())
                draft.nameError = "“\(name)” has saved history. Try \(draft.available)."
                return
            }
            let path = try await Task.detached(priority: .userInitiated) { [state = persistence.fileURL] in
                try LibraryCreation.note.create(name: name, in: location.directory, library: library, stateURL: state, markdown: text, expectedParent: parent.filesystemIdentity) {
                    try permit.authorize()
                }
            }.value
            guard draft.buffer.text.utf8.elementsEqual(text.utf8) else {
                draft.taken.insert(name.lowercased())
                draft.nameError = "Saved \(name). Newer edits remain in this draft."
                return
            }
            noteDrafts.items.removeAll { $0 === draft }
            noteDrafts.history.removeAll { $0 == draft.id }
            noteDrafts.recent.removeAll { $0 == location }
            noteDrafts.recent.insert(location, at: 0)
            noteDrafts.recent = Array(noteDrafts.recent.prefix(5))
            noteDrafts.persist()
            let wasActive = noteDrafts.active === draft
            if wasActive { noteDrafts.park() }
            guard !permit.isRevoked else { return }
            scanLibrary(id: library.id, forceFullHash: false)
            guard wasActive else { return }
            let id = DocumentID(libraryID: library.id, relativePath: path)
            if selectedSidebar != .allLibraries && (selectedSidebar.libraryID != library.id || (selectedSidebar.folderPath ?? "") != location.directory) {
                expandDestination(libraryID: library.id, directory: location.directory)
                selectedSidebar = location.directory.isEmpty ? .library(library.id) : .folder(libraryID: library.id, relativePath: location.directory)
            }
            listFilterQuery = ""
            noteDrafts.savedSelection = (id, draft.buffer.selection)
            sourceEditor.newNoteFocus = id
            openDocument(id)
        } catch ItemOperationError.unavailable {
            draft.accessError = "Can’t check review history. Check review storage before saving."
        } catch DocumentWriteError.conflict, DocumentWriteError.ioFailure(_, EEXIST), DocumentWriteError.invalidFileType {
            draft.taken.insert(name.lowercased())
            draft.nameError = "“\(name)” is taken. Try \(draft.available) and save again."
        } catch DocumentWriteError.ioFailure(_, ESTALE), DocumentWriteError.fileNotFound {
            draft.buffer.requiresChoice = true
            draft.accessError = "Folder changed or unavailable. Choose a folder to continue."
        } catch DocumentWriteError.invalidPath(let reason) {
            draft.nameError = reason
        } catch DocumentWriteError.excludedPath {
            draft.nameError = "Choose a name and folder outside library exclusions."
        } catch {
            draft.accessError = "Couldn’t save. Check the folder and your write access."
        }
    }
}
