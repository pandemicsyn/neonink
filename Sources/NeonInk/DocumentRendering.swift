import Foundation
import NeonInkCore
import NeonInkRendering
import Observation

public struct ReaderRenderBinding: Equatable, Sendable {
    public let documentID: DocumentID
    public let contentRevision: String
    public let attributedStringID: ObjectIdentifier

    public init(
        documentID: DocumentID,
        contentRevision: String,
        attributedStringID: ObjectIdentifier
    ) {
        self.documentID = documentID
        self.contentRevision = contentRevision
        self.attributedStringID = attributedStringID
    }

    public func matches(
        documentID: DocumentID?,
        contentRevision: String?,
        renderedDocument: RenderedMarkdownDocument
    ) -> Bool {
        self.documentID == documentID
            && self.contentRevision == contentRevision
            && attributedStringID == ObjectIdentifier(renderedDocument.attributedString)
    }
}

@MainActor @Observable
final class DocumentRendering {
    struct Layout: Equatable {
        let width: CGFloat
        let theme: ResolvedThemeSnapshot
    }

    private(set) var document: RenderedMarkdownDocument?
    private(set) var binding: ReaderRenderBinding?
    private(set) var task: Task<Void, Never>?
    var isRendering = false
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var activeRender: (id: DocumentID, revision: String, dialect: MarkdownDialect, layout: Layout)?
    @ObservationIgnored private var renderedDialect = MarkdownDialect()
    @ObservationIgnored private var renderedLayout: Layout?
    @ObservationIgnored private var images: WikiImages?
    @ObservationIgnored var didFinish: ((LoadedDocument) -> Void)?
    @ObservationIgnored var documentChanged: (() -> Void)?

    func current(for loaded: LoadedDocument) -> RenderedMarkdownDocument? {
        guard renderedDialect == loaded.dialect, let document, binding?.matches(
            documentID: loaded.id, contentRevision: loaded.contentRevision, renderedDocument: document
        ) == true else { return nil }
        return document
    }

    func canKeep(_ layout: Layout, for loaded: LoadedDocument?) -> Bool {
        // Returning to Read must pick up local images replaced on disk.
        if document?.hasEmbeddedFiles == true { return false }
        if isRendering {
            guard let activeRender, let loaded else { return false }
            return activeRender.id == loaded.id && activeRender.revision == loaded.contentRevision && activeRender.dialect == loaded.dialect && activeRender.layout == layout
        }
        // A cancelled render can leave the previous layout on screen.
        guard let loaded, current(for: loaded) != nil else { return false }
        return renderedLayout == layout
    }

    func cancel() {
        generation &+= 1
        task?.cancel()
        isRendering = false
        activeRender = nil
    }

    func clear() {
        document = nil
        binding = nil
        renderedLayout = nil
        images = nil
        documentChanged?()
    }

    func render(
        _ loaded: LoadedDocument, layout: Layout, wiki: WikiLibrary?,
        imagesChanged: @escaping @MainActor (WikiLibrary) -> Void,
        isCurrent: @escaping @MainActor () -> Bool,
        ready: @escaping @MainActor (RenderedMarkdownDocument, RenderedMarkdownDocument?) -> Void
    ) {
        guard loaded.canRenderRichMarkdown, let ast = loaded.parsedDocument else { return }
        cancel()
        let token = generation
        isRendering = true
        activeRender = (loaded.id, loaded.contentRevision, loaded.dialect, layout)
        let trace = CrashReporting.beginRender(byteCount: Int(loaded.fileSizeBytes))
        if images?.context != wiki {
            images = wiki.map { context in
                WikiImages(context, watch: true) { [weak self] source in
                    guard self?.images === source else { return }
                    imagesChanged(context)
                }
            }
        }
        task = Task { [weak self, images] in
            // A rejected reload can leave the cancelled render's document
            // in place. Release deferred work unless another render took over.
            defer {
                if let self, !self.isRendering { self.didFinish?(loaded) }
            }
            let work = Task.detached(priority: .userInitiated) {
                await MarkdownDocumentRenderer.render(
                    document: ast, outline: loaded.outline, snapshot: layout.theme,
                    contentWidth: layout.width, images: images
                )
            }
            let rendered = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard let self, self.generation == token else {
                trace?.finish(cancelled: true)
                return
            }
            self.activeRender = nil
            self.isRendering = false
            guard !Task.isCancelled, isCurrent() else {
                trace?.finish(cancelled: true)
                return
            }
            trace?.finish(cancelled: false)
            let prior = self.current(for: loaded)
            self.document = rendered
            self.renderedDialect = loaded.dialect
            self.renderedLayout = layout
            self.binding = .init(documentID: loaded.id, contentRevision: loaded.contentRevision,
                                 attributedStringID: ObjectIdentifier(rendered.attributedString))
            self.documentChanged?()
            ready(rendered, prior)
        }
    }
}
