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

    func apply(_ decision: Decision, id: DocumentID, target: ReviewInboxTarget, title: String) async {
        do {
            let result: ReviewActionResult
            switch decision {
            case .review:
                result = try await store.markReviewed(documentID: id, expected: target)
            case .reopen:
                result = try await store.markUnreviewed(documentID: id, expected: target)
            }
            await refresh()
            switch result {
            case .applied:
                record(result)
            case .rejected(.staleRevision):
                let verb = decision == .review ? "marked reviewed" : "returned to Needs Review"
                banner("“\(title)” changed before it could be \(verb).", .warning)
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
        let result = await store.reviewPendingDetails(entries)
        await refresh()
        var messages: [String] = []
        if result.stale > 0 {
            messages.append("\(result.stale) skipped because the file or submission changed.")
        }
        if result.unavailable > 0 {
            messages.append("\(result.unavailable) skipped because the file was unavailable.")
        }
        if result.failed > 0 {
            let item = result.failed == 1 ? "review" : "reviews"
            messages.append("Couldn’t save \(result.failed) \(item). Try again.")
        }
        guard !messages.isEmpty else { return }
        let warning = result.unavailable > 0 || result.failed > 0
        banner("Marked \(result.applied) reviewed. " + messages.joined(separator: " "), warning ? .warning : .info)
    }
}
