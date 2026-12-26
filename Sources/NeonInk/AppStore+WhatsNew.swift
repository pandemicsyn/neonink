import AppKit
import Foundation
import MarkdownKit
import NeonInkCore
import NeonInkRendering

public extension AppStore {
    func openWhatsNew() {
        cancelPendingOpen()
        passageSelection.flushReadingPosition()
        noteDrafts.park()
        if whatsNewUpgradeState.markHandled() {
            saveImmediately()
        }
        if let docID = currentDocumentID, loadedDocument?.id == docID,
           let idx = libraries.firstIndex(where: { $0.id == docID.libraryID }),
           libraries[idx].readingPositions[docID.relativePath] != currentLiveAnchor {
            libraries[idx].readingPositions[docID.relativePath] = currentLiveAnchor
        }

        if sourceEditor.isEditing, let id = currentDocumentID, !isPresentingWhatsNew {
            sourceEditor.readingPosition.parkForWhatsNew(navigationEntry(id))
        }
        isPresentingWhatsNew = true
        isDistractionFree = false

        guard let sourceURL = whatsNewSourceURLProvider() else {
            whatsNewDocument = nil
            whatsNewRenderedDocument = nil
            whatsNewRenderedDocumentBinding = nil
            whatsNewErrorMessage = "Release notes could not be found in this build."
            return
        }

        do {
            let loaded = try WhatsNewReleaseNotes.loadDocument(from: sourceURL)
            whatsNewErrorMessage = nil
            whatsNewDocument = loaded
            startWhatsNewRender(for: loaded)
        } catch {
            whatsNewDocument = nil
            whatsNewRenderedDocument = nil
            whatsNewRenderedDocumentBinding = nil
            whatsNewErrorMessage = "Could not load release notes: \(error.localizedDescription)"
        }
    }

    func closeWhatsNew() {
        guard isPresentingWhatsNew else { return }
        isPresentingWhatsNew = false
        if currentDocumentID != nil, !sourceEditor.isEditing {
            pendingScrollTarget = .anchor(currentLiveAnchor)
            scrollRequestRevision += 1
        }
    }

    func dismissWhatsNewSidebarEntry() {
        if whatsNewUpgradeState.markHandled() {
            saveImmediately()
        }
    }

    func currentRenderedWhatsNewDocument(for loaded: LoadedDocument) -> RenderedMarkdownDocument? {
        guard let rendered = whatsNewRenderedDocument,
              let binding = whatsNewRenderedDocumentBinding,
              binding.matches(
                  documentID: loaded.id,
                  contentRevision: loaded.contentRevision,
                  renderedDocument: rendered
              ) else {
            return nil
        }
        return rendered
    }

    func handleWhatsNewLinkTap(_ target: String) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" || scheme == "mailto" else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    internal func startWhatsNewRender(
        for loaded: LoadedDocument, contentWidth: CGFloat? = nil,
        render: @escaping @Sendable (DocumentNode, [OutlineHeading], ResolvedThemeSnapshot, CGFloat) async -> RenderedMarkdownDocument = {
            await MarkdownDocumentRenderer.render(document: $0, outline: $1, snapshot: $2, contentWidth: $3)
        }
    ) {
        whatsNewRenderTask?.cancel()
        guard loaded.canRenderRichMarkdown, let ast = loaded.parsedDocument else {
            whatsNewRenderedDocument = nil
            whatsNewRenderedDocumentBinding = nil
            return
        }
        activeWhatsNewRenderToken &+= 1
        let token = activeWhatsNewRenderToken
        let snapshot = activeThemeSnapshot
        if let contentWidth { whatsNewContentWidth = contentWidth }
        let width = whatsNewContentWidth ?? effectiveRenderWidth
        let outline = loaded.outline
        let expectedRevision = loaded.contentRevision
        let expectedDocID = loaded.id

        whatsNewRenderTask = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) {
                await render(ast, outline, snapshot, width)
            }
            let rendered = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled,
                  let self,
                  self.activeWhatsNewRenderToken == token,
                  self.whatsNewDocument?.id == expectedDocID,
                  self.whatsNewDocument?.contentRevision == expectedRevision else {
                return
            }
            self.whatsNewRenderedDocument = rendered
            self.whatsNewRenderedDocumentBinding = RenderedDocumentBinding(
                documentID: expectedDocID,
                contentRevision: expectedRevision,
                attributedStringID: ObjectIdentifier(rendered.attributedString)
            )
        }
    }
}
