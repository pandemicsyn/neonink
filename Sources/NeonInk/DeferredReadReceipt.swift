import Foundation
import NeonInkCore

struct DeferredReadReceipt {
    let token: UInt64
    var documentID: DocumentID
    let revision: String
    let sourceText: String?
    let rejectedStoreRevision: String?
    var hasObservedStaleSnapshot: Bool = false

    enum Decision: Equatable {
        case discard, markRead, rescan
    }

    func decision(activeToken: UInt64, activeID: DocumentID, currentRevision: String?, scannedRevision: String?) -> Decision {
        guard token == activeToken, documentID == activeID, currentRevision == revision, let scannedRevision else {
            return .discard
        }
        if scannedRevision == revision { return .markRead }
        if scannedRevision == rejectedStoreRevision, !hasObservedStaleSnapshot { return .rescan }
        return .discard
    }
}
