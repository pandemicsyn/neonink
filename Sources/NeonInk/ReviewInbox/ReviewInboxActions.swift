import Foundation
import NeonInkCore
import NeonInkKit

@MainActor
struct ReviewInboxActions {
    enum Decision {
        case review, reopen
    }

    let store: ReviewInboxStore
    let refresh: () async -> Void
    let record: (ReviewActionResult) -> Void
    let rescan: (UUID) async -> Void
    let banner: (String, StatusBanner.Kind) -> Void

    func apply(_ decision: Decision, id: DocumentID, revision: String, title: String) async {
        do {
            let result: ReviewActionResult
            switch decision {
            case .review:
                result = try await store.markReviewed(documentID: id, expectedRevision: revision)
            case .reopen:
                result = try await store.markUnreviewed(documentID: id, expectedRevision: revision)
            }
            await refresh()
            switch result {
            case .applied:
                record(result)
            case .rejected(.staleRevision):
                let verb = decision == .review ? "marked reviewed" : "returned to Needs Review"
                banner("“\(title)” changed on disk before it could be \(verb).", .warning)
                await rescan(id.libraryID)
            case .rejected(.documentUnavailable):
                banner("“\(title)” is currently unavailable.", .warning)
            case .rejected(.unknownDocument):
                break
            }
        } catch {
            switch decision {
            case .review:
                banner("Could not mark “\(title)” reviewed: \(error.localizedDescription)", .warning)
            case .reopen:
                banner("Could not reopen review for “\(title)”: \(error.localizedDescription)", .warning)
            }
        }
    }

    func reviewPending(_ entries: [ReviewInboxRowItem]) async {
        guard !entries.isEmpty else { return }
        let (appliedCount, staleCount) = await store.reviewPending(entries)
        await refresh()
        if staleCount > 0 {
            banner("Marked \(appliedCount) reviewed. \(staleCount) changed on disk and stayed in Needs Review.", .info)
        }
    }
}
