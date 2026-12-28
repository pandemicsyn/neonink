import Foundation
import NeonInkCore

/// A single read and its review context, before any view receipt is recorded.
public struct WorkspaceDocument: Sendable {
    public let document: LoadedDocument
    public let reviewState: ReviewDocumentState?
    public let comparison: DocumentChangeComparisonContext?
    public let changedWhileOpen: Bool

    /// The caller supplies an authorized library and revalidates it before publishing the result.
    /// For a refresh, pass nil for an excerpt or the complete source under its reconciled identity (including renames).
    @concurrent
    public static func read(
        _ id: DocumentID,
        in library: LibraryRecord,
        reviewStore: ReviewInboxStore? = nil,
        previous: (revision: String, text: String?)? = nil,
        comparison: DocumentChangeComparisonContext? = nil
    ) async throws -> WorkspaceDocument {
        try Task.checkCancellation()
        guard library.id == id.libraryID else { throw CocoaError(.fileReadNoPermission) }
        let document = try DocumentLoader.load(documentID: id, in: library)
        try Task.checkCancellation()
        let revision = document.contentRevision
        let changed = previous.map { $0.revision != revision } ?? false
        let state = await reviewStore?.documentState(for: id)
        try Task.checkCancellation()
        let existing = comparison?.documentID == id ? comparison : nil

        func context(
            title: String, prior: String, text: String?, capturedAt: Date?,
            reason: RetainedSourceUnavailableReason?
        ) -> DocumentChangeComparisonContext {
            DocumentChangeComparisonContext(
                documentID: id, title: title, relativePath: id.relativePath, format: document.format,
                priorRevision: prior, currentRevision: revision, priorText: text, currentText: document.sourceText,
                currentIsExcerpt: document.isTruncatedExcerpt,
                priorCapturedAt: capturedAt, unavailableReason: reason,
                detectedWhileOpen: changed || existing?.detectedWhileOpen == true
            )
        }

        // Keep the durable last-read baseline across successive edits, even if retention expires.
        let next: DocumentChangeComparisonContext?
        if let state, let prior = state.lastReadRevision, prior != revision || !state.isCurrentRevisionRead {
            let retained = await reviewStore?.retainedLastReadSource(for: id)
            try Task.checkCancellation()
            let matching = retained?.revision == prior ? retained : nil
            let cached = existing?.priorRevision == prior ? existing : nil
            next = context(
                title: state.title, prior: prior, text: matching?.text ?? cached?.priorText,
                capturedAt: matching?.capturedAt ?? state.lastReadAt, reason: state.retainedSourceUnavailableReason
            )
        } else if reviewStore != nil, let existing {
            next = context(
                title: existing.title, prior: existing.priorRevision, text: existing.priorText,
                capturedAt: existing.priorCapturedAt, reason: existing.unavailableReason
            )
        } else if reviewStore != nil, changed, let previous {
            next = context(title: id.fileName, prior: previous.revision, text: previous.text, capturedAt: nil, reason: nil)
        } else {
            next = nil
        }
        return WorkspaceDocument(document: document, reviewState: state, comparison: next, changedWhileOpen: changed)
    }
}
