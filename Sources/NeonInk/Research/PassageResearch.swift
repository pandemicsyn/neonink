import AppKit
import NeonInkCore
import NeonInkKit
import Observation

@MainActor
@Observable
final class PassageResearch {
    static let symbol = "globe"
    let documentID: DocumentID
    private(set) var revision: String
    var markdown: String
    let target: NSRange?
    var selection: NSRange
    var generation: UInt64?
    var viewport: NSRect?
    var query: String {
        didSet {
            if oldValue != query { cancel() }
        }
    }

    var results: [ResearchSource]?
    var message: String?
    enum CitationResult: Equatable {
        case added, alreadyLinked, copied, copyFailed, failed(String)

        var text: String {
            switch self {
            case .added: "Link added after your selection. Press ⌘Z in your note to undo."
            case .alreadyLinked: "This passage already links to this source."
            case .copied: "Citation copied"
            case .copyFailed: "Couldn’t copy the citation. Try again."
            case let .failed(reason): "No link was added. " + reason
            }
        }
    }

    var resultIndex: Int?
    private(set) var feedbackID: UUID?
    var citationResult: CitationResult? {
        didSet {
            copyTimer?.cancel()
            copyTimer = nil
            feedbackID = citationResult == nil ? nil : UUID()
        }
    }

    @ObservationIgnored private(set) var copyTimer: Task<Void, Never>?

    func copyCitation(_ source: ResearchSource, at index: Int, confirmationDuration: Duration = .seconds(2), write: (String) -> Bool = { link in
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(link, forType: .string)
    }) {
        guard pending == nil else { return }
        resultIndex = index
        message = nil
        guard let link = ResearchCitation.link(for: source), write(link) else {
            citationResult = .copyFailed
            return
        }
        citationResult = .copied
        copyTimer = Task { [weak self, feedbackID] in
            try? await Task.sleep(for: confirmationDuration)
            guard !Task.isCancelled, let self, self.feedbackID == feedbackID else { return }
            citationResult = nil
        }
    }

    func draftChanged(to text: String) {
        guard citationResult == .added || citationResult == .alreadyLinked,
              !text.utf8.elementsEqual(markdown.utf8) else { return }
        citationResult = nil
    }

    struct Pending: Equatable {
        let id = UUID()
        let edit: EditorTextEdit
    }

    var pending: Pending?

    /// Reuse the search after a citation was saved. Never rebase the target
    /// onto different text, an external edit, or a rendered selection.
    func didSave(_ completion: MarkdownEditorSaveCompletion) {
        guard generation == nil, completion.documentID == documentID,
              !completion.hasRemainingUnsavedChanges,
              SourceTextCodec.utf8BytesEqual(markdown, completion.savedText) else { return }
        revision = completion.writeResult.revision
    }

    func cancelCitation() {
        guard pending != nil else { return }
        pending = nil
        citationResult = .failed("Choose Cite to try again.")
    }

    private(set) var searching = false
    @ObservationIgnored private var request: Task<Void, Never>?

    init(document: LoadedDocument, visible: String, selection: NSRange, generation: UInt64?, viewport: NSRect?, editorRevision: String? = nil) {
        documentID = document.id
        revision = editorRevision ?? document.contentRevision
        let markdown = generation == nil ? visible : EditorSourceNormalizer.normalizeToLF(document.sourceText)
        self.markdown = markdown
        self.selection = selection
        self.generation = generation
        self.viewport = viewport
        target = ResearchCitation.target(in: markdown, visible: visible, selection: selection)
        query = (visible as NSString).substring(with: selection).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    isolated deinit {
        request?.cancel()
        copyTimer?.cancel()
    }

    func cancel() {
        request?.cancel()
        request = nil
        searching = false
        resultIndex = nil
        citationResult = nil
        results = nil
        message = nil
        pending = nil
    }

    @discardableResult
    func search(using service: any WorkspaceResearch) -> Task<Void, Never>? {
        guard !searching, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        cancel()
        searching = true
        let task = Task { [weak self, query, documentID] in
            guard !Task.isCancelled else { return }
            do {
                let sources = try await service.search(query: query, libraryID: documentID.libraryID, requester: .reader)
                guard !Task.isCancelled else { return }
                self?.results = sources.filter(ResearchCitation.isWebSource)
            } catch {
                guard !Task.isCancelled else { return }
                self?.message = (error as? LocalizedError)?.errorDescription ?? "Search couldn’t finish. Check your connection and try again."
            }
            self?.searching = false
        }
        request = task
        return task
    }
}

extension AppStore {
    var canResearchSelection: Bool {
        guard passageResearch?.searching != true, passageResearch?.pending == nil, currentDocumentID != nil, currentDocumentID == loadedDocument?.id, noteDrafts.active == nil else { return false }
        return sourceEditor.isEditing ? sourceEditor.selection.nsRange.length > 0 : passageSelection.hasActionableSelection
    }

    private func useSelection(_ next: PassageResearch) {
        if let previous = passageResearch, previous.documentID == next.documentID, let results = previous.results {
            next.query = previous.query
            next.results = results
            if let target = next.target, CitationPlacement.allows(target, in: next.markdown) {
                next.message = "Choose Cite to add a link after the new selection."
            } else {
                next.message = "We can’t add a link there. Select plain text in your note and choose Use Selection."
            }
        }
        passageResearch?.cancel()
        passageResearch = next
    }

    func submitResearch() {
        guard let research = passageResearch, currentDocumentID == research.documentID,
              research.pending == nil, canSearchExa(for: research.documentID.libraryID) else { return }
        research.search(using: researchService)
    }

    func researchSelection() {
        guard canResearchSelection, let document = loadedDocument else { return }
        if sourceEditor.isEditing {
            let selection = sourceEditor.selection.nsRange
            guard sourceEditor.session.documentID == document.id, let revision = sourceEditor.session.baseRevision,
                  Range(selection, in: sourceEditor.text) != nil else { return }
            useSelection(PassageResearch(document: document, visible: sourceEditor.text, selection: selection,
                                         generation: nil, viewport: sourceEditor.readingPosition.view?.visibleRect, editorRevision: revision))
            return
        }
        let previous = passageResearch
        let summary = passageSelection.selectionSummary
        Task {
            guard case .success(let snapshot) = await passageSelection.capturePassageSnapshot(),
                  currentDocumentID == document.id, loadedDocument?.contentRevision == document.contentRevision,
                  !sourceEditor.isEditing, summary == passageSelection.selectionSummary,
                  snapshot.contentRevision == document.contentRevision,
                  let range = snapshot.selectionRange, let selectedText = snapshot.selectedText,
                  let bounds = Range(range, in: snapshot.visibleText),
                  snapshot.visibleText[bounds].utf8.elementsEqual(selectedText.utf8) else {
                if currentDocumentID == document.id { showBanner("Select the passage again to start research.", kind: .warning) }
                return
            }
            guard previous === passageResearch, noteDrafts.active == nil else { return }
            useSelection(PassageResearch(document: document, visible: snapshot.visibleText, selection: range,
                                         generation: snapshot.documentGeneration, viewport: passageSelection.linkView?.visibleRect))
        }
    }

    /// The rendered document can lag behind an editor autosave. Use the
    /// revision belonging to the surface where the passage was selected.
    /// Insertion still independently verifies the file on disk.
    private func matchesPassage(_ research: PassageResearch) -> Bool {
        guard noteDrafts.active == nil, currentDocumentID == research.documentID,
              loadedDocument?.id == research.documentID else { return false }
        if research.generation != nil { return loadedDocument?.contentRevision == research.revision }
        return sourceEditor.isEditing && sourceEditor.session.documentID == research.documentID
            && !sourceEditor.session.hasActiveConflict && sourceEditor.session.baseRevision == research.revision
    }

    func closeResearch(restore: Bool = true) {
        guard let research = passageResearch else { return }
        research.cancel()
        passageResearch = nil
        guard restore else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, passageResearch == nil, matchesPassage(research) else { return }
            let view: NSTextView?
            if let generation = research.generation {
                guard !sourceEditor.isEditing, passageSelection.documentGeneration == generation else { return }
                view = passageSelection.linkView
            } else {
                guard sourceEditor.isEditing, sourceEditor.text == research.markdown else { return }
                view = sourceEditor.readingPosition.view
            }
            let reader = (view as? NeonInkTextView)?.reader
            reader?.reveal(research.selection)
            let selection = reader?.projection.displayed(research.selection) ?? research.selection
            guard let view, Range(selection, in: view.string) != nil else { return }
            view.window?.makeFirstResponder(view)
            view.setSelectedRange(selection)
            if let viewport = research.viewport, viewport.width == view.visibleRect.width {
                view.scroll(viewport.origin)
            } else {
                view.scrollRangeToVisible(selection)
            }
        }
    }
}

extension AppStore {
    func cite(_ source: ResearchSource, at index: Int? = nil) {
        guard let research = passageResearch, research.pending == nil else { return }
        research.resultIndex = index ?? research.results?.firstIndex(of: source)
        research.citationResult = nil
        research.message = nil
        guard matchesPassage(research), research.documentID.format == .markdown else {
            research.citationResult = .failed("The note changed. Select the passage again and choose Use Selection.")
            return
        }
        if let generation = research.generation {
            guard !sourceEditor.isEditing, generation == passageSelection.documentGeneration,
                  passageSelection.selectionSummary.utf16Range == research.selection else {
                research.citationResult = .failed("Select the passage again and choose Use Selection.")
                return
            }
            guard sourceEditor.canBeginEditing, !sourceEditor.hasRecoverableDraft, !sourceEditor.hasUnpersistedBuffer else {
                research.citationResult = .failed("Open your note, select the passage and choose Use Selection.")
                return
            }
        } else if !sourceEditor.isEditing || sourceEditor.selection.nsRange != research.selection ||
            !sourceEditor.text.utf8.elementsEqual(research.markdown.utf8) {
            research.citationResult = .failed("Select the passage again and choose Use Selection.")
            return
        }
        guard let target = research.target, ResearchCitation.isWebSource(source) else {
            research.citationResult = .failed("Copy the citation and paste it where you want it.")
            return
        }
        guard let edit = ResearchCitation.edit(in: research.markdown, range: target, source: source) else {
            research.citationResult = CitationPlacement.allows(target, in: research.markdown)
                ? .alreadyLinked
                : .failed("Copy the citation and paste it where you want it.")
            return
        }
        research.pending = PassageResearch.Pending(edit: edit)
        if !sourceEditor.isEditing {
            sourceEditor.selectMode(.source)
            Task {
                await sourceEditor.waitForEditorOpen()
                guard passageResearch === research, research.pending != nil, !sourceEditor.isEditing else { return }
                research.pending = nil
                research.citationResult = .failed("Open Source, select the passage and choose Use Selection.")
            }
        }
    }

    /// Runs from the mounted editor, so the change uses its existing undo manager.
    func insertPendingCitation(id requestID: UUID) async {
        guard let research = passageResearch, let pending = research.pending, pending.id == requestID else { return }
        let edit = pending.edit
        guard !Task.isCancelled else {
            research.cancelCitation()
            return
        }
        // The bridge can still be attaching when SwiftUI starts this task.
        let initialSelection = sourceEditor.selection.nsRange
        let id = research.documentID
        let library = library(for: id.libraryID)
        let diskRevision = await Task.detached(priority: .userInitiated) {
            library.flatMap { try? DocumentSource.load(documentID: id, in: $0).contentRevision }
        }.value
        guard passageResearch === research, research.pending == pending else { return }
        guard !Task.isCancelled else {
            research.cancelCitation()
            return
        }
        research.pending = nil
        guard matchesPassage(research), diskRevision == research.revision, sourceEditor.canInsertCitation,
              sourceEditor.session.documentID == id, sourceEditor.session.baseRevision == research.revision,
              sourceEditor.text.utf8.elementsEqual(research.markdown.utf8),
              let view = sourceEditor.readingPosition.view, view.window != nil, !view.isHiddenOrHasHiddenAncestor,
              let coordinator = view.delegate as? EditorTextViewBridge.Coordinator,
              coordinator.undoController.activeCoordinator === coordinator,
              coordinator.undoController.lastDocumentID == sourceEditor.paneState?.documentID,
              coordinator.undoController.lastUndoResetRevision == sourceEditor.session.undoResetRevision,
              !view.hasMarkedText(),
              view.string.utf8.elementsEqual(research.markdown.utf8),
              initialSelection == view.selectedRange(),
              research.generation != nil || view.selectedRange() == research.selection,
              let undo = view.undoManager, undo.isUndoRegistrationEnabled, !undo.isUndoing, !undo.isRedoing,
              view.applyUndoableEdit(edit) else {
            research.citationResult = .failed("Check your note, select the passage and choose Use Selection.")
            return
        }
        research.markdown = view.string
        research.selection = view.selectedRange()
        research.generation = nil
        research.viewport = view.visibleRect
        research.citationResult = .added
        if !view.researchCovered { view.window?.makeFirstResponder(view) }
    }
}
