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
    @ObservationIgnored private var pendingChanges = Set<DocumentID>()
    @ObservationIgnored private var needsCompleteRefresh = true
    @ObservationIgnored private var entryIndices: [DocumentID: Int] = [:]
    @ObservationIgnored private(set) var lastRefreshIDs: Set<DocumentID>?
    @ObservationIgnored private(set) var completeRefreshCount = 0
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
        needsCompleteRefresh = true
        awaitingInitialScan.remove(libraryID)
        entries.removeAll { $0.documentID.libraryID == libraryID }
        comparableRevisions = comparableRevisions.filter { $0.key.libraryID != libraryID }
        readingHistoryLoaded.remove(libraryID)
        readDocuments = readDocuments.filter { $0.libraryID != libraryID }
        changedSinceReading = changedSinceReading.filter { $0.libraryID != libraryID }
        if reviewedReceipt?.documentID.libraryID == libraryID { reviewedReceipt = nil }
    }

    func refresh(libraries: () -> [LibraryRecord], offlineIDs: () -> Set<UUID>, affected: Set<DocumentID>? = nil) async -> Bool {
        guard let reviewInboxStore else {
            entries = []
            comparableRevisions = [:]
            readDocuments = []
            changedSinceReading = []
            reviewBaselineEstablished = false
            return false
        }

        // A read can evict a retained comparison in another library. Register
        // all work before taking the token so a superseding refresh inherits it.
        let evicted = await reviewInboxStore.takeEvictedSnapshotIDs()
        pendingChanges.formUnion(evicted)
        if let affected { pendingChanges.formUnion(affected) }
        else { needsCompleteRefresh = true }
        refreshToken &+= 1
        let token = refreshToken

        if !needsCompleteRefresh {
            let ids = pendingChanges
            let states = await Self.states(for: ids, in: reviewInboxStore)
            let registered = libraries()
            let online = Set(registered.map(\.id)).subtracting(offlineIDs())
            guard refreshToken == token else { return false }
            if online == readingHistoryLoaded, ids.allSatisfy({ online.contains($0.libraryID) }),
               update(ids, from: states, libraries: registered) {
                pendingChanges.removeAll()
                lastRefreshIDs = ids
                return true
            }
            // An Inbox insertion or removal can change duplicate names and row order.
            needsCompleteRefresh = true
        }

        let presentDocs = await reviewInboxStore.inboxCandidates()
        let states = libraries().isEmpty ? [] : await reviewInboxStore.allLibraryStates()
        let libraries = libraries()
        let connectedIDs = Set(libraries.map(\.id)).subtracting(offlineIDs())
        guard refreshToken == token else { return false }
        completeRefreshCount += 1
        needsCompleteRefresh = false
        pendingChanges.removeAll()
        lastRefreshIDs = nil
        let connectedDocs = presentDocs.filter { connectedIDs.contains($0.id.libraryID) }
        readDocuments = Set(connectedDocs.lazy.filter(\.isCurrentRevisionRead).map(\.id))
        changedSinceReading = Set(connectedDocs.lazy.filter(\.hasChangesSinceLastRead).map(\.id))
        comparableRevisions = Dictionary(uniqueKeysWithValues: connectedDocs.compactMap { doc in
            Self.comparableRevision(doc).map { (doc.id, $0) }
        })
        readingHistoryLoaded = connectedIDs
        let libraryNamesByID = Dictionary(uniqueKeysWithValues: libraries.map { ($0.id, $0.displayName) })
        entries = ReviewInboxPresentationAdapter.makeRowItems(
            from: connectedDocs,
            libraryNamesByID: libraryNamesByID
        )
        entryIndices = Dictionary(uniqueKeysWithValues: entries.indices.map { (entries[$0].documentID, $0) })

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

    /// Fetch the batch in one actor turn, without enumerating reading history.
    private static func states(for ids: Set<DocumentID>, in store: isolated ReviewInboxStore) -> [DocumentID: ReviewDocumentState] {
        var states: [DocumentID: ReviewDocumentState] = [:]
        for id in ids { states[id] = store.documentState(for: id) }
        return states
    }

    private func update(_ ids: Set<DocumentID>, from states: [DocumentID: ReviewDocumentState], libraries: [LibraryRecord]) -> Bool {
        var rows: [Int: ReviewInboxRowItem] = [:]
        for id in ids {
            let state = states[id]
            let submitted = state?.presence == .present && state?.status != .baseline
            guard let index = entryIndices[id] else {
                if submitted { return false }
                continue
            }
            guard submitted, let state, entries.indices.contains(index), entries[index].documentID == id,
                  let library = libraries.first(where: { $0.id == id.libraryID }) else { return false }
            let old = entries[index]
            let row = ReviewInboxPresentationAdapter.makeRowItem(
                fromSource: state, libraryName: library.displayName, isDuplicateFileName: old.isDuplicateFileName
            )
            guard row.detectedAt == old.detectedAt else { return false }
            if old != row { rows[index] = row }
        }
        for id in ids {
            let state = states[id]?.presence == .present ? states[id] : nil
            let read = state?.isCurrentRevisionRead == true
            let changed = state?.hasChangesSinceLastRead == true
            if read != readDocuments.contains(id) {
                if read { readDocuments.insert(id) } else { readDocuments.remove(id) }
            }
            if changed != changedSinceReading.contains(id) {
                if changed { changedSinceReading.insert(id) } else { changedSinceReading.remove(id) }
            }
            let revision = state.flatMap(Self.comparableRevision)
            if comparableRevisions[id] != revision { comparableRevisions[id] = revision }
        }
        for (index, row) in rows { entries[index] = row }
        if let receipt = reviewedReceipt, ids.contains(receipt.documentID),
           states[receipt.documentID]?.inboxTarget != receipt.target || states[receipt.documentID]?.status != .reviewed {
            reviewedReceipt = nil
        }
        return true
    }

    private nonisolated static func comparableRevision(_ doc: ReviewDocumentState) -> String? {
        guard doc.hasChangesSinceLastRead, let retained = doc.retainedReadSource,
              retained.revision == doc.lastReadRevision, retained.revision != doc.currentRevision else { return nil }
        return doc.currentRevision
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
