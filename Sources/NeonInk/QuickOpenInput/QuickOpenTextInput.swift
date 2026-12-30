import AppKit
import NeonInkCore
import NeonInkKit
import NeonInkRendering

/// A short-lived approval for one command. Never retain the editor or the rest
/// of the document when only a passage was requested.
@MainActor
struct QuickOpenTextInput {
    enum Kind { case selection, note }

    enum Failure: LocalizedError {
        case note, unavailable, selection, changed, composition, folded, empty
        var errorDescription: String? {
            switch self {
            case .note: "Open a Markdown note first."
            case .unavailable: "We can’t use this note yet. Check its library, exclusions and unsaved changes, then try again."
            case .selection: "Select text in a note first."
            case .changed: "The note or selection changed. Check it and try again."
            case .composition: "Finish entering text in the note first."
            case .folded: "Expand the folded sections and select the text again."
            case .empty: "Add some text to the note first."
            }
        }
    }

    let documentID: DocumentID
    let text: String
    /// For local checklist formatting only. Keep model input byte-for-byte as selected.
    let checklistText: String
    let sourceLink: String?
    let revision: String
    private let root: String
    private let rootIdentity: LibraryRootIdentity?
    private let editorSelection: CommandSelection?
    private let load: UInt64
    private let mode: MarkdownWorkspaceMode
    private let generation: UInt64
    private let edit: UInt64?
    private let reset: Int?
    private let range: NSRange?

    var canReplaceSelection: Bool { range != nil && mode != .read }

    static func sourceLink(for id: DocumentID, in store: AppStore) -> String? {
        store.noteLink(for: id).map { "[Source](<\($0.absoluteString)>)" }
    }

    static func capture(_ kind: Kind, in store: AppStore) throws -> Self {
        let editor = store.sourceEditor
        guard let id = store.currentDocumentID, let document = store.loadedDocument,
              document.id == id, document.format == .markdown, !store.isPresentingWhatsNew, !store.researchCoversReader,
              store.noteDrafts.active == nil else { throw Failure.note }
        guard !store.isLoadingDocument, !store.hasPendingReaderOpen, !editor.isOpening,
              !document.isTruncatedExcerpt, document.fallbackReason == nil,
              let library = store.library(for: id.libraryID), !store.offlineLibraryIDs.contains(id.libraryID),
              !SearchExclusions.isExcluded(relativePath: id.relativePath, in: library),
              !editor.hasRecoverableDraft, !editor.session.hasActiveConflict else { throw Failure.unavailable }

        let text: String
        var checklist: String?
        let range: NSRange?
        let revision: String
        let session = editor.session
        let passage = store.passageSelection
        if editor.isEditing {
            guard editor.canInsertAttachment, session.documentID == id, let base = session.baseRevision,
                  let view = editor.readingPosition.view, view.window != nil, view.isEditable,
                  !view.isHiddenOrHasHiddenAncestor else { throw Failure.unavailable }
            guard !view.hasMarkedText() else { throw Failure.composition }
            guard let coordinator = view.delegate as? EditorTextViewBridge.Coordinator,
                  coordinator.undoController.activeCoordinator === coordinator,
                  coordinator.textView === view, let pane = editor.paneState,
                  coordinator.undoController.isEchoText(session.text, documentID: pane.documentID, undoResetRevision: session.undoResetRevision)
            else { throw Failure.changed }
            revision = base
            if kind == .selection {
                let selected = view.selectedRange()
                guard view.selectedRanges.count == 1, selected.length > 0, selected == session.selection.nsRange,
                      let storage = view.textStorage, NSMaxRange(selected) <= storage.length else { throw Failure.selection }
                guard view.foldFilter?.hidden.contains(where: { $0.overlaps(selected.location..<NSMaxRange(selected)) }) != true else { throw Failure.folded }
                text = storage.mutableString.substring(with: selected)
                // A drag can start at the first word of a nested item.
                // Recover just its missing indentation for local lists,
                // keeping the selection sent to a model exactly as seen.
                let line = storage.mutableString.lineRange(for: NSRange(location: selected.location, length: 0))
                if line.location < selected.location, text.contains(where: \.isNewline) {
                    let prefix = storage.mutableString.substring(with: NSRange(location: line.location, length: selected.location - line.location))
                    let indent = prefix.prefix { $0 == " " || $0 == "\t" }
                    // Spaces after a list marker are separators, not indentation.
                    let body = indent.endIndex == prefix.endIndex ? text[...] : text.drop { $0 == " " || $0 == "\t" }
                    checklist = String(indent) + body
                }
                range = selected
            } else {
                text = session.text
                range = nil
            }
        } else {
            guard !editor.hasUnpersistedBuffer, store.currentDocumentRevision == document.contentRevision else { throw Failure.changed }
            revision = document.contentRevision
            if kind == .selection {
                let summary = passage.selectionSummary
                guard passage.isReady, summary.isActionable, summary.documentGeneration == passage.documentGeneration,
                      summary.documentURL == document.fileURL.standardizedFileURL, summary.contentRevision == revision,
                      let full = summary.utf16Range, let view = passage.linkView, view.window != nil,
                      !view.isHiddenOrHasHiddenAncestor, view.selectedRanges.count == 1,
                      let reader = view.delegate as? SelectableReaderView.Coordinator, reader.textView === view,
                      let storage = view.textStorage else { throw Failure.selection }
                // The reader preserves its selection when focus moves to Quick Open.
                let displayed = reader.projection.displayed(full)
                guard reader.projection.selection(displayed) == full, NSMaxRange(displayed) <= storage.length,
                      view.selectedRange() == displayed || (view.selectedRange().length == 0 && summary.source == .preservedAcrossFocusLoss)
                else { throw Failure.changed }
                text = storage.mutableString.substring(with: displayed)
                if let rendered = reader.parent.effectiveRenderedDocument {
                    checklist = Self.indentedSelection(text, range: full, rendered: rendered)
                }
                range = full
            } else {
                text = document.sourceText
                range = nil
            }
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw kind == .note ? Failure.empty : Failure.selection }
        let link = sourceLink(for: id, in: store)
        return Self(documentID: id, text: text, checklistText: checklist ?? text, sourceLink: link, revision: revision, root: library.rootPath, rootIdentity: library.rootIdentity,
                    editorSelection: CommandSelection(store), load: store.activeLoadToken, mode: editor.mode, generation: editor.isEditing ? session.sessionGeneration : passage.documentGeneration,
                    edit: editor.isEditing ? session.localEditSequence : nil, reset: editor.isEditing ? session.undoResetRevision : nil, range: range)
    }

    func stillCurrent(in store: AppStore) -> Bool {
        guard let current = try? Self.capture(range == nil ? .note : .selection, in: store) else { return false }
        return current.documentID == documentID && current.root == root && current.rootIdentity == rootIdentity &&
            (editorSelection?.matches(store) ?? (current.load == load && current.revision == revision)) &&
            current.mode == mode && current.generation == generation && current.edit == edit && current.reset == reset &&
            current.range == range && current.text.utf8.elementsEqual(text.utf8) &&
            current.checklistText.utf8.elementsEqual(checklistText.utf8)
    }

    /// The renderer records nested list bodies in full UTF-16 coordinates,
    /// outermost first. Paragraph indents alone can flatten deeper levels.
    private static func indentedSelection(_ text: String, range: NSRange, rendered: RenderedMarkdownDocument) -> String {
        guard text.contains(where: \.isNewline) else { return text }
        let bodies = rendered.foldRanges.compactMap { fold in
            fold.kind == .listItem && NSIntersectionRange(fold.body, range).length > 0 ? fold.body : nil
        }
        var listInteriors = IndexSet()
        for block in rendered.blocks where block.kind == .list {
            let visible = NSIntersectionRange(block.range, range)
            if visible.length > 1 { listInteriors.insert(integersIn: (visible.location + 1)..<NSMaxRange(visible)) }
        }
        guard !bodies.isEmpty || !listInteriors.isEmpty else { return text }
        let selected = text as NSString
        var result = ""
        var ends: [Int] = []
        var next = 0
        var offset = 0
        var minimum = Int.max
        while offset < selected.length {
            let line = selected.lineRange(for: NSRange(location: offset, length: 0))
            let position = range.location + offset
            while next < bodies.count, bodies[next].location <= position {
                ends.append(NSMaxRange(bodies[next]))
                next += 1
            }
            while let end = ends.last, end <= position { ends.removeLast() }
            let value = selected.substring(with: line)
            // Line breaks and <br> can wrap a task. Join only unmarked
            // lines inside a list. Other paragraphs keep their own lines.
            if listInteriors.contains(position), result.last?.isNewline == true, !value.allSatisfy(\.isWhitespace),
               value.firstMatch(of: /^\s*(?:[☐☑•]|[0-9]+\.)\s+/) == nil {
                result.removeLast()
                result += " " + value.drop(while: \.isWhitespace)
                offset = NSMaxRange(line)
                continue
            }
            if !value.allSatisfy(\.isWhitespace) {
                // A selection can start several levels in. Indenting its
                // first task by four spaces makes it a Markdown code block.
                minimum = min(minimum, ends.count)
                result += String(repeating: "  ", count: ends.count - minimum)
            }
            result += value
            offset = NSMaxRange(line)
        }
        return result
    }
}
