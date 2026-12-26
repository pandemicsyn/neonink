import Foundation
import NeonInkCore
import Observation

@MainActor
@Observable
final class InboxReadState {
    var task: Task<Void, Never>?
    var deferred: DeferredReadReceipt?

    func record(
        in store: ReviewInboxStore, token: UInt64, id: DocumentID, revision: String, sourceText: String?,
        isCurrent: () -> Bool, rescan: (UUID) async -> Void, refresh: () async -> Void
    ) async throws {
        let result = try await store.markRead(documentID: id, expectedRevision: revision, sourceText: sourceText)
        guard !Task.isCancelled else { return }
        if case .rejected(let rejection) = result {
            guard isCurrent() else { return }
            let rejectedStoreRevision: String?
            switch rejection {
            case .staleRevision(_, _, let currentRevision):
                rejectedStoreRevision = currentRevision
            case .unknownDocument, .documentUnavailable:
                rejectedStoreRevision = nil
            }
            deferred = DeferredReadReceipt(token: token, documentID: id, revision: revision,
                                           sourceText: sourceText, rejectedStoreRevision: rejectedStoreRevision)
            await rescan(id.libraryID)
        }
        if !Task.isCancelled { await refresh() }
    }

    func replay(
        in store: ReviewInboxStore?, token: UInt64, id: DocumentID, revision: String?, scannedRevision: String?,
        rescan: @escaping @MainActor (UUID) async -> Void, onError: (Error) -> Void
    ) async {
        guard var receipt = deferred else { return }
        switch receipt.decision(activeToken: token, activeID: id, currentRevision: revision, scannedRevision: scannedRevision) {
        case .discard:
            deferred = nil
        case .rescan:
            receipt.hasObservedStaleSnapshot = true
            deferred = receipt
            Task { await rescan(id.libraryID) }
        case .markRead:
            deferred = nil
            do {
                _ = try await store?.markRead(documentID: id, expectedRevision: receipt.revision, sourceText: receipt.sourceText)
            } catch {
                onError(error)
            }
        }
    }
}
