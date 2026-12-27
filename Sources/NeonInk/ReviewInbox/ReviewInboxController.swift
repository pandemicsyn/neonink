import AppKit
import Foundation
import NeonInkCore
import NeonInkKit

@MainActor
@Observable
final class ReviewInboxController {
    struct Selection {
        var documentID: DocumentID?
        var loadedID: DocumentID?
        var revision: String?
        var inboxVisible = false
    }

    let reviewInboxStore: ReviewInboxStore?
    private let currentSelection: () -> Selection
    private var selection: Selection { currentSelection() }
    let inboxCursor = DocumentListSelection<ReviewInboxRowItem>()
    var reviewBaselineEstablished = false
    var isRefreshing = false
    var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshToken: UInt64 = 0
    private(set) var readingHistoryLoaded: Set<UUID> = []
    private(set) var readDocuments: Set<DocumentID> = []
    private(set) var changedSinceReading: Set<DocumentID> = []
    private(set) var comparableRevisions: [DocumentID: String] = [:]
    var currentDocumentState: ReviewDocumentState?
    // Launch restores durable requests before the first scan reconciles missing
    // files. Keep them reachable in Inbox without briefly flashing a sidebar badge.
    var awaitingInitialScan: Set<UUID> = []
    var sidebarCounts: ReviewInboxPresentationCounts {
        guard !awaitingInitialScan.isEmpty else { return counts }
        return ReviewInboxPresentation.counts(for: entries.filter { !awaitingInitialScan.contains($0.documentID.libraryID) })
    }

    var counts: ReviewInboxPresentationCounts { ReviewInboxPresentation.counts(for: entries) }

    init(store: ReviewInboxStore?, selection: @escaping () -> Selection) {
        reviewInboxStore = store
        currentSelection = selection
    }

    var filter: ReviewInboxPresentationFilter = .defaultFilter
    var scope: FullTextSearchScope = .allLibraries
    var entries: [ReviewInboxRowItem] = []
    private var reviewedReceipt: ReviewInboxRowItem?
    @ObservationIgnored private var inboxAnnouncementTask: Task<Void, Never>?

    var readerReviewReceipt: ReviewInboxRowItem? {
        guard let receipt = reviewedReceipt, receipt.documentID == selection.documentID,
              receipt.target.revision == selection.revision else { return nil }
        return receipt
    }

    /// A row can be reviewed from its context menu or VoiceOver without opening it.
    var inboxReviewReceipt: ReviewInboxRowItem? {
        guard selection.inboxVisible, let receipt = reviewedReceipt,
              readerReviewReceipt == nil,
              scope.libraryID == nil || scope.libraryID == receipt.documentID.libraryID else { return nil }
        return receipt
    }

    var visibleInbox: [ReviewInboxRowItem] {
        ReviewInboxPresentation.filteredEntries(entries, filter: filter, scopeLibraryID: scope.libraryID)
    }

    var currentSubmission: ReviewInboxRowItem? {
        guard let id = selection.documentID, selection.loadedID == id, let rev = selection.revision else { return nil }
        return entries.first { $0.documentID == id && $0.target.revision == rev }
    }

    func invalidate(libraryID: UUID) {
        refreshToken &+= 1
        awaitingInitialScan.remove(libraryID)
        entries.removeAll { $0.documentID.libraryID == libraryID }
        comparableRevisions = comparableRevisions.filter { $0.key.libraryID != libraryID }
        readingHistoryLoaded.remove(libraryID)
        readDocuments = readDocuments.filter { $0.libraryID != libraryID }
        changedSinceReading = changedSinceReading.filter { $0.libraryID != libraryID }
        if reviewedReceipt?.documentID.libraryID == libraryID { reviewedReceipt = nil }
    }

    func refresh(libraries: () -> [LibraryRecord], offlineIDs: () -> Set<UUID>) async -> Bool {
        refreshToken &+= 1
        let token = refreshToken

        guard let reviewInboxStore else {
            entries = []
            comparableRevisions = [:]
            readDocuments = []
            changedSinceReading = []
            reviewBaselineEstablished = false
            return false
        }

        let presentDocs = await reviewInboxStore.inboxCandidates()
        let states = libraries().isEmpty ? [] : await reviewInboxStore.allLibraryStates()
        guard refreshToken == token else { return false }

        let libraries = libraries()
        let connectedIDs = Set(libraries.map(\.id)).subtracting(offlineIDs())
        let connectedDocs = presentDocs.filter { connectedIDs.contains($0.id.libraryID) }
        readDocuments = Set(connectedDocs.lazy.filter(\.isCurrentRevisionRead).map(\.id))
        changedSinceReading = Set(connectedDocs.lazy.filter(\.hasChangesSinceLastRead).map(\.id))
        comparableRevisions = Dictionary(uniqueKeysWithValues: connectedDocs.compactMap { doc in
            guard doc.hasChangesSinceLastRead, let retained = doc.retainedReadSource,
                  retained.revision == doc.lastReadRevision, retained.revision != doc.currentRevision else { return nil }
            return (doc.id, doc.currentRevision)
        })
        readingHistoryLoaded = connectedIDs
        let libraryNamesByID = Dictionary(uniqueKeysWithValues: libraries.map { ($0.id, $0.displayName) })
        entries = ReviewInboxPresentationAdapter.makeRowItems(
            from: connectedDocs,
            libraryNamesByID: libraryNamesByID
        )

        if let receipt = reviewedReceipt, !entries.contains(where: { $0.id == receipt.id && $0.isReviewed }) {
            reviewedReceipt = nil
        }
        if connectedIDs.isEmpty {
            reviewBaselineEstablished = false
        } else {
            let baselinedIDs = Set(states.filter(\.isBaselined).map(\.libraryID))
            reviewBaselineEstablished = connectedIDs.contains { baselinedIDs.contains($0) }
        }

        return true
    }

    func recordInboxDecision(_ result: ReviewActionResult) {
        guard case .applied(let state) = result else { return }
        inboxAnnouncementTask?.cancel()
        guard let entry = entries.first(where: {
            $0.documentID == state.id && $0.target == state.inboxTarget
        }) else { return }
        if state.status == .reviewed, entry.isReviewed {
            reviewedReceipt = entry
            if selection.inboxVisible {
                inboxCursor.update(visibleInbox, sameIdentity: { $0.documentID == $1.documentID })
            }
        } else {
            guard state.isPendingInInbox, entry.needsReview else { return }
            if reviewedReceipt?.documentID == state.id { reviewedReceipt = nil }
        }

        // Let VoiceOver finish processing the list's change of focus before speaking
        // the result. Recheck the revision and Return target after that transition.
        inboxAnnouncementTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let message = self?.inboxDecisionAnnouncement(for: entry),
                  let app = NSApp, app.isActive else { return }
            NSAccessibility.post(element: app, notification: .announcementRequested, userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue
            ])
        }
    }

    func inboxDecisionAnnouncement(for entry: ReviewInboxRowItem) -> String? {
        guard entries.contains(where: { $0.id == entry.id && $0.isReviewed == entry.isReviewed }) else { return nil }
        if !entry.isReviewed { return "\(entry.fileName) returned to Needs Review." }
        var message = "\(entry.fileName) reviewed in Inbox."
        if readerReviewReceipt?.id == entry.id || inboxReviewReceipt?.id == entry.id {
            message += " Undo is available."
        }
        if selection.inboxVisible, let next = nextInboxTarget {
            message += " Return opens \(next.title)."
        }
        return message
    }

    var nextInboxTarget: ReviewInboxRowItem? {
        inboxCursor.nextInboxTarget(in: visibleInbox, excluding: selection.documentID)
    }
}
