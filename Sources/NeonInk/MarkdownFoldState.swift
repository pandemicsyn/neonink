import Foundation
import NeonInkCore
import NeonInkKit
import Observation

/// One active source coordinate space per window. Read uses disk text and
/// Live uses the editor's LF-normalized buffer. Neither uses rendered offsets.
@MainActor @Observable
final class MarkdownFoldState {
    private(set) var documentID: DocumentID?
    private(set) var model: MarkdownFolds?
    var hasLiveFolds = false
    private(set) var closed: Set<MarkdownFoldID> = []
    @ObservationIgnored private(set) var isUsingEditor = false

    /// A partial draft can temporarily hide entire sections from the parser.
    /// Only a disk parse or an explicit action may change the saved choices.
    @ObservationIgnored private(set) var wanted: Set<MarkdownFoldID> = []
    // The observed model publishes completion. Its generation also guards
    // both success and failure when a newer source supersedes a parse.
    @ObservationIgnored private(set) var modelRevision = 0
    @ObservationIgnored private var deferredRevision: String?
    @ObservationIgnored weak var mountedReader: SelectableReaderView.Coordinator?
    weak var reader: SelectableReaderView.Coordinator?
    @ObservationIgnored private weak var store: AppStore?
    @ObservationIgnored private(set) var pending: Task<Void, Never>?

    init(store: AppStore? = nil) {
        self.store = store
    }

    isolated deinit { pending?.cancel() }

    func refresh(_ document: LoadedDocument?, editor: MarkdownEditorSession? = nil, waitForRender: Bool = false) {
        deferredRevision = nil
        guard let document, document.format == .markdown, !document.isTruncatedExcerpt, document.fallbackReason == nil else {
            modelRevision &+= 1
            pending?.cancel()
            pending = nil
            if model != nil { model = nil }
            isUsingEditor = false
            documentID = nil
            wanted = []
            closed = []
            return
        }
        let editing = editor?.documentID == document.id
        update(document.id, source: editing ? editor?.text ?? document.sourceText : document.sourceText,
               dialect: document.dialect, editing: editing,
               deferUntilRendered: waitForRender && !editing ? document.contentRevision : nil)
    }

    func readerReady(_ document: LoadedDocument) {
        guard documentID == document.id, deferredRevision == document.contentRevision else { return }
        refresh(document)
    }

    func update(_ id: DocumentID, source: String, dialect: MarkdownDialect, editing: Bool, deferUntilRendered revision: String? = nil) {
        modelRevision &+= 1
        let generation = modelRevision
        deferredRevision = nil
        pending?.cancel()
        let debounce = editing && isUsingEditor && id == documentID
        if !debounce, hasLiveFolds { hasLiveFolds = false }
        isUsingEditor = editing
        // Never offer controls against stale offsets while typing or reloading.
        if model != nil { model = nil }
        if id != documentID {
            documentID = id
            wanted = store?.closedFolds(for: id) ?? []
            closed = wanted
        }
        // Avoid competing with the initial render for unfolded notes. Saved
        // folds need their coordinates as soon as the reader is installed.
        if wanted.isEmpty, let revision {
            pending = nil
            deferredRevision = revision
            return
        }
        pending = Task(priority: .utility) { [weak self] in
            do {
                if debounce { try await Task.sleep(for: .milliseconds(180)) }
                let parsed = try await MarkdownFolds.parse(source, dialect: dialect)
                try Task.checkCancellation()
                guard let self, modelRevision == generation else { return }
                model = parsed
                closed = parsed.restored(wanted)
                if !editing { saveChoices(closed) }
                pending = nil
            } catch {
                // A failed current parse releases the reader's pending restore
                // without pruning saved IDs. Superseded tasks must do nothing.
                guard let self, modelRevision == generation else { return }
                model = .empty
                pending = nil
            }
        }
    }

    var hidden: [MarkdownFolds.Span] { model?.hidden(closed: closed) ?? [] }

    func toggle(_ id: MarkdownFoldID) {
        guard model?.regions.contains(where: { $0.id == id }) == true else { return }
        setClosed(closed.symmetricDifference([id]))
    }

    func foldAll() {
        guard let model else { return }
        setClosed(Set(model.regions.map(\.id)))
    }

    func close(_ ids: Set<MarkdownFoldID>) { setClosed(closed.union(ids)) }

    func open(_ ids: Set<MarkdownFoldID>) { setClosed(closed.subtracting(ids)) }

    func unfoldAll() {
        closed = []
        saveChoices([])
    }

    @discardableResult
    func reveal(utf16 offset: Int) -> Bool {
        reveal(utf16: offset..<offset)
    }

    @discardableResult
    func reveal(utf16 target: Range<Int>) -> Bool {
        guard let model, !closed.isEmpty else { return false }
        let open = model.regions.compactMap { region -> MarkdownFoldID? in
            let body = region.body.utf16
            let intersects = target.isEmpty ? body.contains(target.lowerBound) : body.overlaps(target)
            return intersects && closed.contains(region.id) ? region.id : nil
        }
        guard !open.isEmpty else { return false }
        setClosed(closed.subtracting(open))
        return true
    }

    private func setClosed(_ ids: Set<MarkdownFoldID>) {
        let updated = wanted.subtracting(closed).union(ids)
        closed = ids
        saveChoices(updated)
    }

    private func saveChoices(_ ids: Set<MarkdownFoldID>) {
        guard ids != wanted, let documentID else { return }
        wanted = ids
        store?.saveClosedFolds(ids, for: documentID)
    }
}
