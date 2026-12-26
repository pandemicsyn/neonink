import AppKit
import NeonInkCore
import NeonInkKit
import NeonInkRendering

extension AppStore {
    func startAutosaving(after delay: Duration = .milliseconds(650), newNoteDelay: Duration = .seconds(1)) {
        sourceEditor.session.startAutosaving(after: delay)
        noteDrafts.autosave = NewNoteAutosave(store: self, delay: newNoteDelay)
    }

    /// Browsing stays put underneath a draft. Its list, sidebar and commands
    /// follow the proposed destination until the writer leaves the editor.
    var documentScope: SidebarSelection {
        guard let draft = noteDrafts.presented, noteDrafts.previousSidebar == selectedSidebar else { return selectedSidebar }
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
        sourceEditor.needsDraftFlush || noteDrafts.needsFlush || noteDrafts.autosave?.hasWork == true
            || standaloneWindows?.hasPendingAutosaves == true
    }

    var workspaceDraftFlushIsCurrent: Bool {
        !noteDrafts.needsFlush && noteDrafts.autosave?.hasWork != true && !sourceEditor.session.needsFlushBeforeQuit
            && standaloneWindows?.hasPendingAutosaves != true
    }

    func flushWorkspaceDrafts() async -> Bool {
        await noteDrafts.autosave?.flush()
        let windowsOK = await standaloneWindows?.flushAutosaves() ?? true
        let editorOK = await sourceEditor.flushPendingDraft()
        let notesOK = await noteDrafts.flushBeforeClosing()
        return editorOK && notesOK && windowsOK && workspaceDraftFlushIsCurrent
    }

    func validateNoteLocations() {
        collectDraft?.validate(creationLibraries)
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
            noteDrafts.autosave?.finishEditing(previous)
            if previous.buffer.untouched && !previous.saving {
                noteDrafts.items.removeAll { $0 === previous }
            } else {
                noteDrafts.history.append(.draft(previous.id))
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

    func discardNote(_ draft: NoteDraft) {
        guard noteDrafts.active === draft, !draft.saving else { return }
        // Unlike Back, discard is final even if the previous file is
        // missing or still downloading. Never leave a detached editor live.
        draft.owner = nil
        draft.probeID = UUID()
        draft.probe?.cancel()
        draft.probe = nil
        noteDrafts.active = nil
        noteDrafts.items.removeAll { $0 === draft }
        noteDrafts.history.removeAll { $0 == .draft(draft.id) }
        noteDrafts.persist()
        returnFromDraft()
    }

    func returnFromDraft() {
        // A second Back can step past a slow target. Leave the chain in
        // place until the selected file actually opens.
        var history = noteDrafts.history
        if let entry = pendingDraftReturn, let index = history.lastIndex(of: .file(entry)) {
            history.removeSubrange(index...)
        }
        let previous = history.popLast()
        if case .file(let entry) = previous {
            startDocumentOpen(DocumentOpenRequest(id: entry.documentID, navigation: entry, returningFromDraft: true))
            return
        }
        cancelPendingOpen()
        noteDrafts.park()
        if case .draft(let id) = previous, let last = noteDrafts.items.first(where: { $0.id == id }) {
            noteDrafts.history = history
            noteDrafts.active = last
            // A parked draft may have missed a reconnect or a parent replacement.
            locate(last, at: last.buffer.location, explicit: false)
            return
        }
        middlePane = noteDrafts.previousPane
        let responder = noteDrafts.previousResponder
        DispatchQueue.main.async { [weak self] in
            guard let self, noteDrafts.presented == nil else { return }
            if let view = responder as? NSView, let window = view.window {
                window.makeFirstResponder(view)
            } else if let responder { NSApp?.keyWindow?.makeFirstResponder(responder) }
        }
    }

    func noteFolderName(_ location: NoteLocation?) -> String? {
        guard let location else { return nil }
        if let folder = location.directory.unicodeScalars.split(separator: "/").last.map(String.init), !folder.isEmpty {
            return folder
        }
        return library(for: location.library.id) == nil ? location.library.displayName : libraryLabel(for: location.library.id)
    }

    func canReconnectDraftLibrary(_ draft: NoteDraft) -> Bool {
        guard draft.disconnected, let location = draft.buffer.location else { return false }
        return NoteDrafts.canReconnect(location, libraries: libraries, offline: offlineLibraryIDs)
    }

    func locate(_ draft: NoteDraft, at location: NoteLocation?, explicit: Bool = true, inferParent: Bool = false) {
        guard !draft.saving else { return }
        let token = UUID()
        draft.probeID = token
        draft.taken = []
        draft.nameError = nil
        draft.nameErrorBlocksFilename = false
        draft.accessError = nil
        draft.disconnected = false
        draft.buffer.location = location
        if explicit {
            draft.chooseNewDestination()
        }
        draft.probe = nil
        guard let location else { return }
        guard creationLibraries.contains(where: location.matches) else {
            draft.disconnected = true
            draft.accessError = NoteDrafts.unavailableFolderMessage(for: location, libraries: libraries, offline: offlineLibraryIDs)
            return
        }
        draft.probe = Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try LibraryCreation.existingNames(in: location.directory, library: location.library) }
            }.value
            guard token == draft.probeID else { return }
            draft.probe = nil
            let names: (identity: FilesystemIdentity, names: Set<String>)
            switch result {
            case .success(let found):
                names = found
            case .failure(let error):
                if case DocumentWriteError.libraryUnavailable = error {
                    draft.disconnected = true
                    draft.accessError = NoteDrafts.unavailableFolderMessage(for: location, libraries: libraries, offline: offlineLibraryIDs)
                    return
                }
                if inferParent && !draft.disconnected && noteDrafts.active === draft {
                    draft.buffer.location = nil
                    suggestSoleRoot(for: draft, needsConfirmation: true)
                    return
                }
                draft.buffer.requiresChoice = true
                draft.accessError = NoteDrafts.probeFailureMessage(
                    error: error, location: location, libraries: libraries, offline: offlineLibraryIDs
                )
                return
            }
            let identity = LibraryRootIdentity(filesystemIdentity: names.identity,
                                               volumeUUID: location.library.rootIdentity?.volumeUUID)
            guard draft.buffer.parent?.matches(identity) != false else {
                draft.buffer.requiresChoice = true
                draft.accessError = "This folder changed. Check where to save your note and choose the folder again."
                return
            }
            draft.buffer.parent = identity
            draft.taken = names.names
            if explicit || draft.wantsAutosave { draft.requestAutosave() }
            if noteDrafts.active === draft {
                expandDestination(libraryID: location.library.id, directory: location.directory)
            }
        }
    }

    func hasNoteHistory(_ target: DocumentID, library: LibraryRecord) async throws -> Bool {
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
        if let autosave = noteDrafts.autosave {
            await autosave.saveNow(draft)
        } else {
            await createNoteFile(draft, automatically: false)
        }
    }

    func createNoteFile(_ draft: NoteDraft, automatically: Bool) async {
        let original = draft.filename
        let originalLocation = draft.buffer.location
        while let probe = draft.probe { await probe.value }
        guard !Task.isCancelled, !draft.saving, !draft.confirmingDiscard, draft.editor?.hasMarkedText() != true else { return }
        // ⌘S replaces the timer. If the writer moved on during the folder
        // check, finish the same eligible save without reopening the note.
        let automatically = automatically || (noteDrafts.autosave != nil && noteDrafts.active !== draft)
        if automatically {
            guard noteDrafts.items.contains(where: { $0 === draft }), draft.canAutosave,
                  !draft.isNameBlocked, !draft.disconnected else { return }
        } else {
            guard noteDrafts.active === draft else { return }
        }
        guard !draft.buffer.requiresChoice, let location = draft.buffer.location, let parent = draft.buffer.parent, let library = creationLibraries.first(where: location.matches) else {
            if !automatically { draft.editingPath = true }
            return
        }
        let name = draft.filename
        guard automatically || originalLocation == location else {
            draft.accessError = "The folder changed to “\(notePath(location))”. Check it, then save again."
            return
        }
        guard automatically || original == name else {
            draft.nameError = "The name changed to “\(name)”. Save again to use it."
            draft.nameErrorBlocksFilename = false
            return
        }
        if draft.manualNameError != nil || draft.hasManualConflict {
            if !automatically {
                draft.focusNameRequest += 1
                draft.editingPath = true
            }
            return
        }
        let permit = LibraryCreationPermit(library)
        draft.authorization = permit
        draft.saving = true
        draft.accessError = nil
        draft.editingPath = false
        noteDrafts.persist()
        defer { draft.saving = false; draft.authorization = nil }
        do {
            if let saved = try await writeNewNote(draft, automatically: automatically, location: location, parent: parent.filesystemIdentity, permit: permit) {
                await finishCreatingNote(draft, saved: saved, location: location, permit: permit, automatically: automatically)
            }
        } catch ItemOperationError.unavailable {
            draft.accessError = "Your note is still a draft. We couldn’t check for earlier reviews under this name. Try saving again once reviews are available."
        } catch DocumentWriteError.ioFailure(_, ESTALE), DocumentWriteError.rootIdentityChanged {
            draft.buffer.requiresChoice = true
            draft.accessError = "This folder changed. Check where to save your note and choose the folder again."
        } catch DocumentWriteError.fileNotFound {
            draft.buffer.requiresChoice = true
            draft.accessError = "We can’t reach this folder. Choose another folder."
        } catch DocumentWriteError.libraryUnavailable {
            draft.disconnected = true
            draft.accessError = NoteDrafts.unavailableFolderMessage(for: location, libraries: libraries, offline: offlineLibraryIDs)
        } catch DocumentWriteError.invalidPath {
            let message = LibraryCreationMessage.invalidPath(name: name, directory: location.directory, kind: .note)
            if LibraryCreation.pathIsTooLong(directory: location.directory, leaf: name) {
                draft.accessError = message
            } else {
                draft.nameError = message
                draft.nameErrorBlocksFilename = true
                if !automatically { draft.focusNameRequest += 1 }
            }
            if !automatically { draft.editingPath = true }
        } catch DocumentWriteError.excludedPath {
            let result = LibraryCreationMessage.excludedPath(directory: location.directory, library: library, kind: .note)
            if result.skippedFolder {
                draft.buffer.requiresChoice = true
                draft.accessError = result.message
            } else {
                draft.nameError = result.message
                draft.nameErrorBlocksFilename = true
                if !automatically { draft.focusNameRequest += 1 }
            }
            if !automatically { draft.editingPath = true }
        } catch {
            draft.accessError = "We couldn’t save this note. Check that you can add files to this folder in Finder."
        }
    }

    private struct CreatedNote: Sendable {
        let id: DocumentID
        let text: String
        let revision: String
    }

    private func writeNewNote(
        _ draft: NoteDraft, automatically: Bool, location: NoteLocation,
        parent: FilesystemIdentity, permit: LibraryCreationPermit
    ) async throws -> CreatedNote? {
        let library = permit.library
        // The original folder listing can be stale. A generated name may
        // advance, but never change a name the writer explicitly chose.
        let attempts = automatically && draft.buffer.name.isEmpty ? 8 : 1
        for attempt in 1...attempts {
            guard !permit.isRevoked, !Task.isCancelled else { return nil }
            let name = draft.filename
            let target = DocumentID(libraryID: library.id, relativePath: location.directory.isEmpty ? name : location.directory + "/" + name)
            if try await hasNoteHistory(target, library: library) {
                draft.taken.insert(name.lowercased())
                if attempt < attempts { continue }
                draft.nameError = "“\(name)” has history from an earlier note here. Try “\(draft.available)”."
                draft.nameErrorBlocksFilename = !draft.buffer.name.isEmpty
                if !automatically, !draft.buffer.name.isEmpty {
                    draft.focusNameRequest += 1
                    draft.editingPath = true
                }
                return nil
            }
            guard !automatically || draft.hasContent else { return nil }
            let text = draft.buffer.text
            do {
                return try await Task.detached(priority: .userInitiated) { [state = persistence.fileURL] in
                    let path = try LibraryCreation.note.create(
                        name: name, in: location.directory, library: library, stateURL: state,
                        markdown: text, expectedParent: parent
                    ) { try permit.authorize() }
                    return CreatedNote(
                        id: DocumentID(libraryID: library.id, relativePath: path), text: text,
                        revision: DocumentRevisionHasher.sha256Hex(data: Data(text.utf8))
                    )
                }.value
            } catch DocumentWriteError.conflict, DocumentWriteError.ioFailure(_, EEXIST), DocumentWriteError.invalidFileType {
                draft.taken.insert(name.lowercased())
                if attempt < attempts { continue }
                if draft.buffer.name.isEmpty {
                    draft.nameError = "“\(name)” is taken. Choose another name or press ⌘S to use “\(draft.available)”."
                    draft.nameErrorBlocksFilename = false
                } else {
                    draft.nameError = nil
                    draft.nameErrorBlocksFilename = false
                    if !automatically {
                        draft.focusNameRequest += 1
                        draft.editingPath = true
                    }
                }
            }
        }
        return nil
    }

    private func finishCreatingNote(
        _ draft: NoteDraft, saved: CreatedNote, location: NoteLocation, permit: LibraryCreationPermit, automatically: Bool
    ) async {
        draft.didCreateFile(saved.id, revision: saved.revision)
        let destination = NavigationEntry(
            documentID: saved.id, anchor: nil, mode: draft.showsSource ? .source : .live,
            revision: saved.revision, selection: draft.buffer.selection.nsRange,
            viewport: draft.editor?.visibleRect, editorViewport: draft.editor.flatMap { MarkdownViewport.capture(in: $0) }
        )
        if !permit.isRevoked {
            for index in noteDrafts.history.indices where noteDrafts.history[index] == .draft(draft.id) {
                noteDrafts.history[index] = .file(destination)
            }
        } else {
            noteDrafts.history.removeAll { $0 == .draft(draft.id) }
        }
        noteDrafts.recent.removeAll { $0 == location }
        noteDrafts.recent.insert(location, at: 0)
        noteDrafts.recent = Array(noteDrafts.recent.prefix(5))
        let wasActive = noteDrafts.active === draft
        if wasActive {
            noteDrafts.park(keepingHistory: true)
            if hasPendingReaderOpen, !permit.isRevoked { noteDrafts.history.append(.file(destination)) }
        }
        var transferred = false
        if !permit.isRevoked {
            scanLibrary(id: saved.id.libraryID, forceFullHash: false)
            // A user-initiated open keeps the draft active during preflight.
            // Don't replace that request, even if its download is still pending.
            if wasActive, !hasPendingReaderOpen {
                if selectedSidebar != .allLibraries && (selectedSidebar.libraryID != saved.id.libraryID || (selectedSidebar.folderPath ?? "") != location.directory) {
                    expandDestination(libraryID: saved.id.libraryID, directory: location.directory)
                    selectedSidebar = location.directory.isEmpty ? .library(saved.id.libraryID) : .folder(libraryID: saved.id.libraryID, relativePath: location.directory)
                }
                if !automatically { listFilterQuery = "" }
                transferred = await openSavedNote(draft, at: destination, savedText: saved.text, automatically: automatically)
            }
        }
        var published = saved
        if !transferred, !SourceTextCodec.utf8BytesEqual(draft.buffer.text, saved.text),
           let updated = await saveRemainingText(draft, saved: saved, permit: permit) {
            // An edit made during this second write belongs to the draft,
            // even if it happens to match the *first* version on disk.
            published = updated
            draft.buffer.createdRevision = updated.revision
        }
        if transferred || SourceTextCodec.utf8BytesEqual(draft.buffer.text, published.text) {
            noteDrafts.items.removeAll { $0 === draft }
        } else {
            let name = saved.id.fileName
            draft.taken.insert(name.lowercased())
            draft.buffer.requiresChoice = true
            draft.nameError = "Saved \(name). Newer edits remain in this draft."
            draft.nameErrorBlocksFilename = false
        }
        noteDrafts.persist()
    }

    /// The writer moved on while the file was opening. Commit any final
    /// keystrokes against the exact revision we just created, without
    /// redirecting the visible editor or creating a second file.
    private func saveRemainingText(_ draft: NoteDraft, saved: CreatedNote, permit: LibraryCreationPermit) async -> CreatedNote? {
        await sourceEditor.waitForPendingClose(of: saved.id)
        guard !permit.isRevoked else { return nil }
        let text = draft.buffer.text
        // Navigation can cancel the transfer after the session opens. Let
        // that session own the write and its disk revision in this case.
        if sourceEditor.session.documentID == saved.id {
            guard let result = await sourceEditor.saveInterruptedCreation(text, revision: saved.revision) else { return nil }
            return CreatedNote(id: saved.id, text: text, revision: result.revision)
        }
        do {
            let (result, data) = try await Task.detached(priority: .userInitiated) { [state = persistence.fileURL] in
                let data = Data(text.utf8)
                let result = try HumanMarkdownSaveService.save(
                    library: permit.library, path: saved.id.relativePath,
                    expectedRevision: saved.revision, data: data, stateURL: state
                ) { try permit.authorize() }
                return (result, data)
            }.value
            reloadAfterHumanSave(saved.id, saved: .init(revision: result.revision, data: data, identity: result.filesystemIdentity))
            return CreatedNote(id: saved.id, text: text, revision: result.revision)
        } catch {
            return nil
        }
    }
}
