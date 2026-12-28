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
        if live == revision {
            return rendered.mermaidDiagrams.first { $0.id == diagramID && $0.source == source }
        }
        var match: RenderedMermaidDiagram?
        for diagram in rendered.mermaidDiagrams where diagram.source == source {
            guard match == nil else { return nil }
            match = diagram
        }
        return match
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
        guard library(for: origin.document.libraryID) != nil else {
            showBanner("Add the original library again to open this diagram.", kind: .warning)
            return
        }
        if currentDocumentID == origin.document, openingMode == nil, !sourceEditor.isEditing,
           !sourceEditor.isOpening, let loaded = loadedDocument, loaded.id == origin.document,
           let rendered = currentRenderedDocument(for: loaded) {
            cancelPendingOpen()
            leaveItemContext()
            noteDrafts.park()
            isPresentingWhatsNew = false
            isDocumentChangesPresented = false
            documentReview.dismissComparison()
            if showSourceView { toggleSourceView() }
            revealDiagram(origin, in: rendered, revision: loaded.contentRevision)
            return
        }
        let navigation = NavigationEntry(documentID: origin.document, anchor: nil, mode: .read)
        startDocumentOpen(DocumentOpenRequest(id: origin.document, navigation: navigation, diagram: origin))
        await loadTask?.value
        await renderTask?.value
    }

    func revealDiagram(_ origin: DiagramWindowOrigin, in rendered: RenderedMarkdownDocument, revision: String) {
        guard currentDocumentID == origin.document, !sourceEditor.isEditing, !showSourceView else { return }
        // Reveal the reader for both the jump and the changed-diagram warning.
        if researchCoversReader { closeResearch(restore: false) }
        guard let diagram = origin.resolve(in: rendered, revision: revision) else {
            showBanner("The original diagram has changed. Check the current document.", kind: .warning)
            return
        }
        pendingScrollTarget = .diagram(diagram.id)
        scrollRequestRevision &+= 1
    }
}
