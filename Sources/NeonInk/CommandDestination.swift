import AppKit
import NeonInkCore
import NeonInkKit
import NeonInkLinks

/// A selection belongs to one editor lifetime, including unsaved edits.
struct CommandSelection {
    let id: DocumentID
    let library: LibraryRecord
    let revision: String
    let text: String
    let range: NSRange
    let identity: FilesystemIdentity
    private let sessionID: ObjectIdentifier
    private let generation: UInt64
    private let sequence: UInt64
    private let reset: Int

    @MainActor init?(_ store: AppStore) {
        let editor = store.sourceEditor
        let session = editor.session
        guard let id = session.documentID, let library = store.library(for: id.libraryID),
              let revision = session.baseRevision, let identity = session.editingFileIdentity,
              editor.isEditing, store.currentDocumentID == id,
              store.noteDrafts.active == nil, !store.isPresentingWhatsNew, !store.researchCoversReader,
              !session.hasActiveConflict, session.isEditable, session.draftRecovery == nil else { return nil }
        self.id = id
        self.library = library
        self.revision = revision
        self.identity = identity
        sessionID = ObjectIdentifier(session)
        text = editor.text
        range = editor.selection.nsRange
        generation = session.sessionGeneration
        sequence = session.localEditSequence
        reset = session.undoResetRevision
    }

    @MainActor func matches(_ store: AppStore) -> Bool { resolved(in: store) != nil }

    @MainActor fileprivate func resolved(in store: AppStore) -> Self? {
        guard let now = Self(store), sessionID == now.sessionID, id == now.id, DocumentDownload.matches(library, now.library),
              range == now.range, generation == now.generation, sequence == now.sequence, reset == now.reset,
              text.utf8.elementsEqual(now.text.utf8) else { return nil }
        if revision == now.revision, identity == now.identity { return now }
        guard let saved = store.sourceEditor.session.lastEditorWrite, saved.generation == generation,
              saved.sequence == sequence, saved.previous == revision, saved.previousIdentity == identity,
              saved.revision == now.revision, saved.identity == now.identity else { return nil }
        return now
    }
}

struct CommandDestination {
    enum Failure: LocalizedError {
        case unavailable, cloud, changed, editor, draft, currentEdit, readOnly, tooLarge, empty

        var errorDescription: String? {
            switch self {
            case .empty: "Write something before adding it to the note."
            case .unavailable: "We can’t open this file. Check that it’s still there and that you can open it in Finder."
            case .cloud: "Open this file to download it from iCloud."
            case .changed: "The note changed. Check it again before you continue."
            case .editor: "We couldn’t make this change. Open the note in Live or Source, check your selection and try again."
            case .currentEdit: "Finish saving your current note before adding to another note."
            case .draft: "Open the note and check your unsaved changes first."
            case .readOnly: "You can’t edit this note. Check its permissions in Finder."
            case .tooLarge: "This note is too large to edit here. Copy your text and open the file."
            }
        }
    }

    let id: DocumentID
    let library: LibraryRecord
    let revision: String
    let identity: FilesystemIdentity
    let text: String
    private let canWrite: Bool
    private(set) var hasDraft = false
    var writable: Bool { canWrite && !hasDraft }
    let selection: CommandSelection?

    var link: URL? {
        guard id.format == .markdown else { return nil }
        return NoteLink(library: id.libraryID, path: id.relativePath, heading: nil).url
    }

    /// Pinned, bounded reads only. The same checks run again at confirmation,
    /// even if the file monitor hasn't delivered a change yet.
    @concurrent private static func read(_ id: DocumentID, in library: LibraryRecord, stateURL: URL,
                                         selection: CommandSelection?) async throws -> Self {
        try Task.checkCancellation()
        return try ICloudDrive.withoutMaterializing {
            let info = ICloudDrive.current.metadata(in: library, relativePath: id.relativePath)
            if info.needsDownload { throw Failure.cloud }
            let url = library.rootURL.appendingPathComponent(id.relativePath, isDirectory: false)
            guard info.isLocal else { throw Failure.unavailable }
            let limit = DocumentLoader.defaultMaxRenderBytes
            if id.format == .html {
                let raw = try MCPReadService.readRaw(library: library, path: id.relativePath, maxBytes: limit)
                guard raw.path == id.relativePath, let identity = LibraryFileSystem.fileIdentity(of: url),
                      let text = String(data: raw.data, encoding: .utf8) else { throw Failure.unavailable }
                return Self(id: id, library: library, revision: raw.revision, identity: identity, text: text, canWrite: false, selection: nil)
            }
            let raw = try HumanMarkdownReadService.read(library: library, path: id.relativePath, maxBytes: limit, stateURL: stateURL)
            guard raw.canonicalRelativePath == id.relativePath, let identity = raw.filesystemIdentity,
                  selection == nil || (selection?.identity == identity && selection?.revision == raw.revision) else { throw Failure.changed }
            guard let text = selection?.text ?? SourceTextCodec.decode(raw.data)?.editorText else { throw Failure.unavailable }
            let writable = FileManager.default.isWritableFile(atPath: url.path) &&
                FileManager.default.isWritableFile(atPath: url.deletingLastPathComponent().path)
            return Self(id: id, library: library, revision: raw.revision, identity: identity, text: text,
                        canWrite: writable, selection: selection)
        }
    }

    @MainActor static func preview(_ id: DocumentID, in store: AppStore, origin: CommandSelection? = nil) async throws -> Self {
        guard let library = store.library(for: id.libraryID), !store.offlineLibraryIDs.contains(id.libraryID) else { throw Failure.unavailable }
        let selection = origin ?? CommandSelection(store)
        let active: CommandSelection?
        if let selection, selection.id == id {
            guard let resolved = selection.resolved(in: store) else { throw Failure.changed }
            active = resolved
        } else { active = nil }
        var result: Self
        do {
            result = try await read(id, in: library, stateURL: store.persistence.fileURL, selection: active)
        } catch let error as Failure { throw error }
        catch DocumentReadError.fileTooLarge, DocumentWriteError.inputTooLarge { throw Failure.tooLarge }
        catch { throw Failure.unavailable }
        if active == nil, id.format == .markdown {
            result.hasDraft = await store.editorDraftStore.loadResult(for: id) != .missing
        }
        try result.validate(in: store)
        return result
    }

    /// A provider can spend time loading a key or starting a helper. Repeat
    /// the bounded file check at its last synchronous permission checkpoint.
    @MainActor func matchesDisk(in store: AppStore) -> Bool {
        guard id.format == .markdown, DocumentDownload.matches(library, store.library(for: id.libraryID)),
              !store.offlineLibraryIDs.contains(id.libraryID) else { return false }
        let active = selection?.resolved(in: store)
        if selection != nil, active == nil { return false }
        return (try? ICloudDrive.withoutMaterializing {
            let info = ICloudDrive.current.metadata(in: library, relativePath: id.relativePath)
            guard info.isLocal, !info.needsDownload,
                  let result = try? HumanMarkdownReadService.read(library: library, path: id.relativePath,
                                                                  maxBytes: DocumentLoader.defaultMaxRenderBytes, stateURL: store.persistence.fileURL)
            else { return false }
            return result.canonicalRelativePath.utf8.elementsEqual(id.relativePath.utf8) &&
                result.filesystemIdentity == (active?.identity ?? identity) && result.revision == (active?.revision ?? revision)
        }) ?? false
    }

    @MainActor private func validate(in store: AppStore) throws {
        try Task.checkCancellation()
        guard DocumentDownload.matches(library, store.library(for: id.libraryID)),
              !store.offlineLibraryIDs.contains(id.libraryID), selection?.matches(store) != false else { throw Failure.changed }
    }

    @MainActor func recheck(in store: AppStore) async throws {
        _ = try await checked(in: store)
    }

    @MainActor private func checked(in store: AppStore) async throws -> Self {
        try validate(in: store)
        let latest = try await Self.preview(id, in: store, origin: selection)
        guard DocumentDownload.matches(library, latest.library) else { throw Failure.changed }
        if let selection {
            // Only a session receipt can advance the original snapshot across a save.
            guard let current = selection.resolved(in: store), current.identity == latest.identity,
                  current.revision == latest.revision else { throw Failure.changed }
        } else if latest.identity != identity || latest.revision != revision { throw Failure.changed }
        if writable && latest.hasDraft { throw Failure.draft }
        if writable && !latest.writable { throw Failure.readOnly }
        return selection == nil ? self : latest
    }

    func addition(_ input: String) -> String? {
        let words = EditorSourceNormalizer.normalizeToLF(input)
        guard !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let gap = text.isEmpty || text.hasSuffix("\n\n") ? "" : text.hasSuffix("\n") ? "\n" : "\n\n"
        return gap + words + (words.hasSuffix("\n") ? "" : "\n")
    }

    func markdownLink(for origin: CommandSelection) -> String? {
        guard let link, let range = Range(origin.range, in: origin.text) else { return nil }
        let before = origin.text[..<range.lowerBound]
        guard before.last != "!", before.last != "\\", before.last != "[",
              CitationPlacement.allowsLink(origin.range, in: origin.text) else { return nil }
        let label = range.isEmpty ? DocumentLocations.stem(id) : String(origin.text[range])
        guard !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !label.contains(where: \.isNewline) else { return nil }
        let escaped = label.unicodeScalars.map { "\\[]*_~`<>|&".unicodeScalars.contains($0) ? "\\" + String($0) : String($0) }.joined()
        var href = link.absoluteString
        if id.libraryID == origin.id.libraryID {
            let directory = LibraryFileSystem.pathComponents(origin.id.relativePath).dropLast()
            let parts = LibraryFileSystem.pathComponents(id.relativePath)
            let common = zip(directory, parts).prefix { $0.utf8.elementsEqual($1.utf8) }.count
            let relative = (Array(repeating: "..", count: directory.count - common) + parts.dropFirst(common)).joined(separator: "/")
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~/")
            guard let encoded = relative.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
            href = encoded
        }
        return "[\(escaped)](\(href))"
    }

    @MainActor func insertLink(at origin: CommandSelection, in store: AppStore) async throws {
        guard origin.matches(store), let markdown = markdownLink(for: origin) else { throw Failure.editor }
        try await recheck(in: store)
        let source = try await Self.preview(origin.id, in: store, origin: origin)
        try validate(in: store)
        try source.apply(markdown, range: origin.range, in: store, action: "Insert Note Link")
    }

    @MainActor func replaceSelection(with text: String, in store: AppStore, action: String) async throws {
        guard let selection else { throw Failure.editor }
        let current = try await checked(in: store)
        try current.apply(text, range: selection.range, in: store, action: action)
    }

    @MainActor func append(_ input: String, in store: AppStore, stillCurrent: @MainActor () -> Bool = { true }) async throws {
        guard let addition = addition(input) else { throw Failure.empty }
        try await insertAtEnd(addition, offset: text.utf16.count, action: "Add to Note", in: store, stillCurrent: stillCurrent)
    }

    @MainActor func addTag(_ name: String, in store: AppStore, stillCurrent: @MainActor () -> Bool = { true }) async throws {
        guard store.canTag(id) else { throw Failure.unavailable }
        let insertion = try await MarkdownTagInsertion.make(tag: name, in: text)
        try await insertAtEnd(insertion.text, offset: insertion.offset, action: "Add Tag", in: store) {
            stillCurrent() && store.canTag(id)
        }
    }

    /// Opening through the reader preserves navigation history and draft recovery.
    /// Never write around an unmounted editor or a pending conflict.
    @MainActor private func insertAtEnd(_ addition: String, offset: Int, action: String, in store: AppStore,
                                        stillCurrent: @MainActor () -> Bool) async throws {
        guard !hasDraft else { throw Failure.draft }
        guard writable else { throw Failure.readOnly }
        let editor = store.sourceEditor
        if selection == nil {
            try await recheck(in: store)
            guard stillCurrent() else { throw Failure.changed }
            guard !editor.hasUnpersistedBuffer, !editor.session.hasActiveConflict, !editor.session.hasUnsavedChanges,
                  !store.hasPendingReaderOpen, store.noteDrafts.active == nil else { throw Failure.currentEdit }
            if store.researchCoversReader { store.closeResearch(restore: false) }
            if store.currentDocumentID != id || store.loadedDocument?.id != id || store.isPresentingWhatsNew {
                store.startDocumentOpen(DocumentOpenRequest(id: id))
                await store.loadTask?.value
            }
            try validate(in: store)
            guard store.currentDocumentID == id, store.loadedDocument?.id == id else { throw Failure.editor }
            await store.presentDefaultMarkdownMode()
            try validate(in: store)
            guard store.currentDocumentID == id, store.loadedDocument?.id == id else { throw Failure.editor }
            guard !editor.hasRecoverableDraft else { throw Failure.draft }
            if !editor.isEditing && !editor.isOpening { editor.beginEditing() }
            await editor.waitForEditorOpen()
            // Opening the session precedes SwiftUI mounting the editor and its undo manager.
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while editor.isEditing, editor.session.documentID == id, ContinuousClock.now < deadline {
                if let view = editor.readingPosition.view, view.window != nil,
                   let bridge = view.delegate as? EditorTextViewBridge.Coordinator,
                   bridge.undoController.lastDocumentID == editor.paneState?.documentID { break }
                try await Task.sleep(for: .milliseconds(16))
            }
        }
        let current = try await checked(in: store)
        guard stillCurrent() else { throw Failure.changed }
        try current.apply(addition, preservingSelection: true, range: NSRange(location: offset, length: 0), in: store, action: action)
    }

    @MainActor private func apply(_ replacement: String, preservingSelection: Bool = false, range: NSRange, in store: AppStore, action: String) throws {
        try validate(in: store)
        let editor = store.sourceEditor
        guard writable else { throw Failure.readOnly }
        guard !store.hasPendingReaderOpen, !store.isPresentingWhatsNew, !store.researchCoversReader, store.noteDrafts.active == nil,
              store.currentDocumentID == id, editor.session.documentID == id, editor.session.baseRevision == revision,
              editor.session.editingFileIdentity == identity, editor.canInsertAttachment, editor.canInsertCitation, editor.text.utf8.elementsEqual(text.utf8),
              let view = editor.readingPosition.view, view.window != nil, !view.isHiddenOrHasHiddenAncestor,
              let coordinator = view.delegate as? EditorTextViewBridge.Coordinator,
              coordinator.undoController.activeCoordinator === coordinator,
              coordinator.undoController.lastDocumentID == editor.paneState?.documentID,
              coordinator.undoController.lastUndoResetRevision == editor.session.undoResetRevision,
              !view.hasMarkedText(), view.string.utf8.elementsEqual(text.utf8),
              selection == nil || view.selectedRange() == selection?.range,
              let undo = view.undoManager, undo.isUndoRegistrationEnabled, !undo.isUndoing, !undo.isRedoing,
              let replaced = Range(range, in: text) else { throw Failure.editor }
        guard text.utf8.count - text[replaced].utf8.count + replacement.utf8.count <= DocumentLoader.defaultMaxRenderBytes else {
            throw Failure.tooLarge
        }
        let normalized = EditorSourceNormalizer.normalizeToLF(replacement)
        let end = NSRange(location: range.location + normalized.utf16.count, length: 0)
        var caret = preservingSelection ? selection?.range ?? end : end
        // Joining an existing tag line can put the insertion just before
        // trailing whitespace. Keep the cursor with the original text.
        if preservingSelection, selection != nil, caret.location > range.location {
            caret.location += normalized.utf16.count
        } else if preservingSelection, selection != nil, NSMaxRange(caret) > range.location {
            caret.length += normalized.utf16.count
        }
        let viewport = view.visibleRect
        guard view.applyUndoableEdit(EditorTextEdit(replacementRange: range, replacementText: normalized,
                                                    resultingSelection: caret, actionName: action)) else { throw Failure.editor }
        if preservingSelection, selection != nil { view.scroll(viewport.origin) }
        // When this action opened another note, the window's old responder is
        // often the document list. Give Undo to the editor after sheet dismissal.
        if store.isQuickOpenPresented || store.tagRequest != nil || store.showsTagBrowser { store.editorAfterSheet = view }
    }
}
