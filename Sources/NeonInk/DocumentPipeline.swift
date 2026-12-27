import Foundation
import NeonInkCore
import NeonInkKit
import NeonInkRendering
import Observation

/// Owns the reader's lifetime after navigation has authorized an open.
/// Reloads retain the last good document until a replacement passes both guards.
@MainActor @Observable
final class DocumentPipeline {
    enum OpenError: Error { case changeUnavailable }

    enum Intent {
        case open(userInitiated: Bool)
        case reload
    }

    struct ViewReceipt {
        let token: UInt64
        let documentID: DocumentID
        let revision: String
        let sourceText: String?
        let shouldMarkReadOnSuccess: Bool
    }

    let rendering = DocumentRendering()
    private(set) var token: UInt64 = 0
    private(set) var task: Task<Void, Never>?
    private(set) var receipt: ViewReceipt?
    let inboxReads = InboxReadState()
    var isLoading = false
    var revision: String?
    var document: LoadedDocument? {
        didSet {
            if oldValue?.id != document?.id || oldValue?.contentRevision != document?.contentRevision {
                documentChanged?()
            }
        }
    }

    @ObservationIgnored var documentChanged: (() -> Void)?

    func consumeReceipt(for id: DocumentID, token: UInt64) -> ViewReceipt? {
        guard let receipt, receipt.documentID == id, receipt.token == token else { return nil }
        self.receipt = nil
        return receipt
    }

    func shutdown() {
        invalidate()
        inboxReads.task?.cancel()
    }

    private func cancelLoad() {
        task?.cancel()
        isLoading = false
    }

    func reset() {
        invalidate()
        revision = nil
        document = nil
        rendering.clear()
    }

    private func invalidate() {
        token &+= 1
        cancelLoad()
        rendering.cancel()
        receipt = nil
        inboxReads.deferred = nil
    }

    func load(
        _ id: DocumentID, in library: LibraryRecord, intent: Intent,
        reviewStore: ReviewInboxStore?, comparison: DocumentChangeComparisonContext? = nil,
        expectedRevision: String? = nil,
        selection: @escaping @MainActor () -> DocumentID?,
        prepare: @escaping @MainActor (UInt64) async -> Bool,
        validate: @escaping @MainActor () async -> Bool,
        failed: @escaping @MainActor (Error) -> Void = { _ in },
        ready: @escaping @MainActor (WorkspaceDocument, UInt64) async -> Void
    ) {
        let markRead: Bool
        switch intent {
        case .open(let userInitiated):
            reset()
            markRead = userInitiated
        case .reload:
            invalidate()
            markRead = false
        }
        isLoading = document == nil
        let previous = document.flatMap { loaded in
            revision.map { (revision: $0, text: loaded.sourceText) }
        }
        let generation = token
        task = Task { [weak self] in
            @MainActor func current() -> Bool {
                !Task.isCancelled && self?.token == generation && selection() == id
            }
            defer {
                // A scan can rename the selection before it schedules the replacement load.
                if self?.token == generation, selection() == id { self?.isLoading = false }
            }
            guard current(), await prepare(generation), current() else { return }
            if case .reload = intent {
                // Finder may have evicted the file since the monitor event.
                let drive = ICloudDrive.current
                let local = await Task.detached(priority: .userInitiated) {
                    drive.metadata(in: library, relativePath: id.relativePath).isLocal
                }.value
                guard current(), local else { return }
            }
            do {
                let result = try await WorkspaceDocument.read(
                    id, in: library, reviewStore: reviewStore, previous: previous, comparison: comparison
                )
                guard current(), await validate(), current(), let self else { return }
                let loaded = result.document
                // A path may have been reused between the scan and the click.
                if let expectedRevision, loaded.contentRevision != expectedRevision {
                    throw OpenError.changeUnavailable
                }
                self.isLoading = false
                self.document = loaded
                self.revision = loaded.contentRevision
                if !loaded.canRenderRichMarkdown || loaded.parsedDocument == nil {
                    self.rendering.cancel()
                    self.rendering.clear()
                }
                self.receipt = ViewReceipt(
                    token: generation, documentID: id, revision: loaded.contentRevision,
                    sourceText: loaded.isTruncatedExcerpt ? nil : loaded.sourceText,
                    shouldMarkReadOnSuccess: markRead
                )
                await ready(result, generation)
            } catch {
                if current(), case .open = intent { failed(error) }
            }
        }
    }

    func render(
        _ loaded: LoadedDocument, selection: @escaping @MainActor () -> DocumentID?,
        layout: DocumentRendering.Layout, wiki: WikiLibrary?,
        imagesChanged: @escaping @MainActor (WikiLibrary) -> Void,
        ready: @escaping @MainActor (RenderedMarkdownDocument, RenderedMarkdownDocument?) -> Void
    ) {
        let selected = selection()
        guard selected == nil || selected == loaded.id else { return }
        rendering.render(loaded, layout: layout, wiki: wiki, imagesChanged: imagesChanged, isCurrent: { [weak self] in
            selection() == selected && self?.document?.id == loaded.id && self?.document?.contentRevision == loaded.contentRevision
        }, ready: ready)
    }
}
