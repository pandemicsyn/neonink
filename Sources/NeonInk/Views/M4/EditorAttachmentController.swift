import AppKit
import NeonInkCore
import NeonInkKit
import UniformTypeIdentifiers

@MainActor
final class EditorAttachmentController {
    struct Request: Sendable {
        let copy: @Sendable ([AttachmentInput]) async throws -> AttachmentResult
        let current: @MainActor () -> Bool
        /// The library and note at the time of the drop, and where to report copies.
        var context: WikiLibrary?
        var receipts: AttachmentReceipts?

        @MainActor func record(_ result: AttachmentResult, of total: Int, linked: Bool) -> AttachmentReceipt? {
            guard let context, !result.copies.isEmpty else { return nil }
            let receipt = AttachmentReceipt(context: context, copies: result.copies, reused: total - result.copies.count, linked: linked)
            receipts?.record(receipt)
            return receipt
        }
    }

    private static let images: [NSPasteboard.PasteboardType] = [.png, .tiff, .init(UTType.jpeg.identifier), .init(UTType.heic.identifier)]
    static let types: [NSPasteboard.PasteboardType] = [.fileURL] + images
    private let request: () -> Request?
    private let message: (String, Bool) -> Void
    private let unavailable: String

    init(unavailable: String = "Check that the note is open for editing and try again.",
         message: @escaping (String, Bool) -> Void, request: @escaping () -> Request?) {
        self.unavailable = unavailable
        self.message = message
        self.request = request
    }

    static func editor(_ controller: AppEditorController, undo: EditorUndoController) -> EditorAttachmentController {
        EditorAttachmentController(message: { [weak store = controller.store] text, warning in
            store?.showBanner(text, kind: warning ? .warning : .info)
        }) { [weak controller, weak undo] in
            guard let controller, let store = controller.store, let id = controller.session.documentID,
                  let library = store.library(for: id.libraryID) else { return nil }
            let revision = controller.session.undoResetRevision
            let generation = controller.session.sessionGeneration
            let context = WikiLibrary(library: library, source: id)
            let writer = AttachmentWriter(context: context, stateURL: store.persistence.fileURL)
            return Request(copy: { try writer.insert($0) }, current: { [weak controller, weak store, weak undo] in
                guard let controller, let store, let undo, let current = store.library(for: id.libraryID) else { return false }
                return controller.canInsertAttachment && controller.session.sessionGeneration == generation
                    && store.currentDocumentID == id && controller.session.documentID == id
                    && controller.session.undoResetRevision == revision && undo.lastUndoResetRevision == revision
                    && undo.lastDocumentID == controller.paneState?.documentID && context == WikiLibrary(library: current, source: id)
            }, context: context, receipts: controller.attachmentReceipts)
        }
    }

    static func draft(_ draft: NoteDraft, store: AppStore) -> EditorAttachmentController {
        EditorAttachmentController(unavailable: "Choose a folder for this note before adding files.",
                                   message: { [weak store] text, warning in store?.showBanner(text, kind: warning ? .warning : .info) }) { [weak draft, weak store] in
            guard let draft, let store, let location = draft.buffer.location, let parent = draft.buffer.parent else { return nil }
            let path = location.directory.isEmpty ? "Draft.md" : location.directory + "/Draft.md"
            let context = WikiLibrary(library: location.library, source: DocumentID(libraryID: location.library.id, relativePath: path))
            let writer = AttachmentWriter(context: context, stateURL: store.persistence.fileURL, draftParent: parent.filesystemIdentity)
            return Request(copy: { try writer.insert($0) }, current: { [weak draft, weak store] in
                guard let draft, let store else { return false }
                return store.noteDrafts.active === draft && !draft.saving && !draft.buffer.requiresChoice
                    && draft.buffer.location == location && draft.buffer.parent == parent
                    && store.creationLibraries.contains(where: location.matches)
            }, context: context, receipts: draft.attachmentReceipts)
        }
    }

    static func standalone(_ view: MarkdownSourceTextView) -> EditorAttachmentController {
        EditorAttachmentController(unavailable: "To add files, open this note’s folder as a library.", message: { [weak view] text, _ in
            guard let window = view?.window else { return }
            let alert = NSAlert()
            alert.messageText = text
            alert.beginSheetModal(for: window)
        }, request: { nil })
    }

    /// Finder exports real file URLs alongside display names. Browsers and office apps
    /// often supply an image of selected text. Keep the text unless every item is a
    /// file or the string is an empty/object-replacement fallback or the
    /// image’s own address. A URL alone without matching metadata may be text.
    static func accepts(_ board: NSPasteboard) -> Bool {
        guard board.availableType(from: types) != nil, let items = board.pasteboardItems, !items.isEmpty else { return false }
        return !items.contains { item in
            guard !item.types.contains(.fileURL), let string = item.string(forType: .string) else { return false }
            if item.availableType(from: images) != nil, let address = item.string(forType: .URL),
               let url = URL(string: address), url.scheme != nil, URL(string: string) == url { return false }
            return !string.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FFFC}"))).isEmpty
        }
    }

    static func inputs(_ board: NSPasteboard, limits: AttachmentLimits = .standard) throws -> [AttachmentInput] {
        guard let items = board.pasteboardItems, !items.isEmpty else { throw AttachmentFailure.unsupported }
        guard items.count <= limits.items else { throw AttachmentFailure.tooMany }
        var total = 0
        return try items.map { item in
            if let string = item.string(forType: .fileURL) { return .finderFile(string) }
            guard let type = item.availableType(from: images), let data = item.data(forType: type) else { throw AttachmentFailure.unsupported }
            total += data.count
            guard total <= limits.batchBytes else { throw AttachmentFailure.tooLarge }
            return .image(data)
        }
    }

    func receive(_ board: NSPasteboard, in view: MarkdownSourceTextView, at offset: Int? = nil) {
        guard view.isEditable, let request = request(), request.current() else { return warn(unavailable) }
        if view.hasMarkedText() { view.unmarkText() }
        let range = offset.map { NSRange(location: $0, length: 0) } ?? view.selectedRange()
        let inputs: [AttachmentInput]
        do { inputs = try Self.inputs(board) } catch { return warn(error.localizedDescription) }
        let anchor = InsertionAnchor(view, range: range)
        Task { [weak view] in
            defer { anchor.stop() }
            var progressShown = false
            let progress = Task {
                try await Task.sleep(for: .milliseconds(350))
                try Task.checkCancellation()
                if request.current() {
                    progressShown = true
                    message("Adding files…", false)
                }
            }
            do {
                let result = try await Task.detached(priority: .userInitiated) { try await request.copy(inputs) }.value
                progress.cancel()
                anchor.stop()
                guard let view, view.attachments === self, view.isEditable, !view.hasMarkedText(), request.current(),
                      let range = anchor.range, view.applyUndoableEdit(EditorTextEdit(
                          replacementRange: range, replacementText: result.markdown,
                          resultingSelection: NSRange(location: range.location + result.markdown.utf16.count, length: 0),
                          actionName: "Add Attachments"
                      )) else {
                    _ = request.record(result, of: inputs.count, linked: false)
                    return warn(Self.interrupted(result.copies))
                }
                let success = inputs.count == 1 ? "Added an attachment." : "Added \(inputs.count) attachments."
                if progressShown { message(success, false) }
                // A message left open for another note isn't on screen here.
                let showing = request.receipts?.isExpanded == true && request.receipts?.receipt(for: request.context?.source) != nil
                if !result.copies.isEmpty, request.receipts != nil, !showing { view.insertionAwaitingResize = view.selectedRange() }
                if let receipt = request.record(result, of: inputs.count, linked: true) {
                    announce("\(receipt.title). \(receipt.detail)")
                } else if result.copies.isEmpty {
                    announce(success + (inputs.count == 1 ? " It was already in this library." : " They were already in this library."))
                } else {
                    announce(success)
                }
            } catch {
                progress.cancel()
                if case DocumentWriteError.lockTimeout = error {
                    warn("The library is busy. Try adding the attachment again.")
                } else if case DocumentWriteError.excludedPath = error {
                    warn("This location is excluded. Choose a file and a note outside excluded folders.")
                } else {
                    warn((error as? AttachmentFailure ?? .folder).localizedDescription)
                }
            }
        }
    }

    static func interrupted(_ copies: [String]) -> String {
        let reason = "The note changed before we could insert the links."
        guard let first = copies.first else { return reason + " Check the note and try again." }
        func shortened(_ text: String, to count: Int) -> String {
            text.unicodeScalars.count <= count ? text : "…" + String(text.unicodeScalars.suffix(count))
        }
        let folder = shortened((first as NSString).deletingLastPathComponent, to: 80)
        let names = copies.prefix(3).map { shortened(($0 as NSString).lastPathComponent, to: 44) }.joined(separator: ", ")
        let count = copies.count == 1 ? "one file" : "\(copies.count) files"
        let more = copies.count > 3 ? " and \(copies.count - 3) more" : ""
        return reason + " We copied \(count) to “\(folder)” in the original library (\(names)\(more))."
    }

    private func warn(_ text: String) {
        message(text, true)
        announce(text)
    }

    private func announce(_ text: String) {
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    /// Observe only for the duration of a copy. Never replace newly typed text if
    /// an edit intersects the selection that was going to be replaced.
    @MainActor private final class InsertionAnchor {
        var range: NSRange?
        private var observer: NSObjectProtocol?

        init(_ view: MarkdownSourceTextView, range: NSRange) {
            guard let storage = view.textStorage else { return }
            self.range = range
            observer = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil) { [weak self, weak view] _ in
                MainActor.assumeIsolated {
                    guard let storage = view?.textStorage, storage.editedMask.contains(.editedCharacters) else { return }
                    self?.update(storage.editedRange, delta: storage.changeInLength)
                }
            }
        }

        func stop() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
        }

        private func update(_ edit: NSRange, delta: Int) {
            guard let current = range else { return }
            if NSMaxRange(edit) - delta <= current.location {
                range?.location += delta
            } else if edit.location < NSMaxRange(current) {
                range = nil
            }
        }
    }
}

extension MarkdownSourceTextView {
    func paste(from board: NSPasteboard, plain: Bool = false) {
        if revealSelectedFolds() { return }
        guard isEditable else { return NSSound.beep() }
        if !plain, let attachments, EditorAttachmentController.accepts(board) {
            attachments.receive(board, in: self)
        } else if let string = board.string(forType: .string) {
            _ = insertPlainLFText(string)
        } else if !plain {
            NSSound.beep()
        }
    }
}
