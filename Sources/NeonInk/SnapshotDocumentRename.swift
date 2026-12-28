import Foundation
import NeonInkCore

/// Follow one edge of a rename map, including swaps. A read receipt belongs
/// to a specific revision, while an open comparison keeps its original texts.
struct SnapshotDocumentRename {
    let source: DocumentID
    let target: DocumentID
    private let document: DocumentSnapshot?

    init?(_ current: DocumentID?, renamed: [DocumentID: DocumentID], in snapshot: LibrarySnapshot) {
        guard let current, let target = renamed[current], target != current else { return nil }
        source = current
        self.target = target
        document = snapshot.documents[target]
    }

    func remap(_ receipt: DeferredReadReceipt) -> DeferredReadReceipt? {
        guard receipt.documentID == source else { return receipt }
        guard document?.revision == receipt.revision else { return nil }
        var moved = receipt
        moved.documentID = target
        return moved
    }

    func remap(_ comparison: DocumentChangeComparisonContext) -> DocumentChangeComparisonContext {
        guard comparison.documentID == source else { return comparison }
        return DocumentChangeComparisonContext(
            documentID: target,
            title: document?.item.title ?? comparison.title,
            relativePath: target.relativePath,
            format: target.format,
            priorRevision: comparison.priorRevision,
            currentRevision: comparison.currentRevision,
            priorText: comparison.priorText,
            currentText: comparison.currentText,
            currentIsExcerpt: comparison.currentIsExcerpt,
            priorCapturedAt: comparison.priorCapturedAt,
            unavailableReason: comparison.unavailableReason,
            detectedWhileOpen: comparison.detectedWhileOpen
        )
    }
}
