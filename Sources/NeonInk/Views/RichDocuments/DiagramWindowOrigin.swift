import AppKit
import NeonInkCore
import NeonInkRendering

struct DiagramWindowOrigin: Hashable {
    let document: DocumentID
    let revision: String?
    let diagramID: String
    let ordinal: Int
    let source: String
    let section: String?

    var title: String {
        if let section, !section.isEmpty { return section }
        return "Diagram \(ordinal)"
    }

    var subtitle: String { "\(document.fileName) · Diagram \(ordinal)" }

    /// An ordinal alone must never redirect an old viewer to an unrelated diagram.
    func resolve(in rendered: RenderedMarkdownDocument, revision live: String) -> RenderedMermaidDiagram? {
        let matches = rendered.mermaidDiagrams.filter { $0.source == source }
        if live == revision { return matches.first { $0.id == diagramID } }
        return matches.count == 1 ? matches.first : nil
    }
}

@MainActor
final class DiagramWindows {
    private var open: [DiagramWindowOrigin: MermaidDiagramZoomWindowController] = [:]

    func viewer(for origin: DiagramWindowOrigin, show: @escaping () -> Void) -> MermaidDiagramZoomWindowController {
        if let viewer = open[origin] { return viewer }
        let viewer = MermaidDiagramZoomWindowController()
        viewer.showInDocument = show
        viewer.onClosed = { [weak self] in self?.open.removeValue(forKey: origin) }
        open[origin] = viewer
        return viewer
    }

    func close(libraryID: UUID) {
        let targets = open.filter { $0.key.document.libraryID == libraryID }
        for viewer in targets.values { viewer.close() }
    }
}

extension AppStore {
    func showDiagramInDocument(_ origin: DiagramWindowOrigin) async {
        guard library(for: origin.document.libraryID) != nil else { return }
        sourceEditor.cancelReaderJump()
        if currentDocumentID != origin.document || sourceEditor.isEditing {
            openDocument(origin.document, userInitiated: false)
            await loadTask?.value
        }
        guard currentDocumentID == origin.document else { return }
        if showSourceView { toggleSourceView() }
        await renderTask?.value
        guard currentDocumentID == origin.document, let loaded = loadedDocument,
              loaded.id == origin.document, let rendered = currentRenderedDocument(for: loaded) else { return }
        guard let diagram = origin.resolve(in: rendered, revision: loaded.contentRevision) else {
            showBanner("The original diagram has changed. Check the current document.", kind: .warning)
            return
        }
        pendingScrollTarget = .diagram(diagram.id)
        scrollRequestRevision &+= 1
    }
}
