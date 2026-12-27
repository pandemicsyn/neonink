import Foundation
import NeonInkCore
import NeonInkKit

@MainActor
extension AppStore {
    public var reviewInboxFilter: ReviewInboxPresentationFilter {
        get { inbox.filter }
        set { inbox.filter = newValue }
    }

    public var reviewInboxScope: FullTextSearchScope {
        get { inbox.scope }
        set { inbox.scope = newValue }
    }

    public var reviewInboxEntries: [ReviewInboxRowItem] {
        get { inbox.entries }
        set { inbox.entries = newValue }
    }

    public var reviewBaselineEstablished: Bool {
        get { inbox.reviewBaselineEstablished }
        set { inbox.reviewBaselineEstablished = newValue }
    }

    public var isRefreshingReviewInbox: Bool {
        get { inbox.isRefreshing }
        set { inbox.isRefreshing = newValue }
    }

    public var currentDocumentReviewState: ReviewDocumentState? {
        get { inbox.currentDocumentState }
        set { inbox.currentDocumentState = newValue }
    }

    var refreshReviewInboxTask: Task<Void, Never>? {
        get { inbox.refreshTask }
        set { inbox.refreshTask = newValue }
    }

    var markReadTask: Task<Void, Never>? { inboxReads.task }
    var changedSinceReading: Set<DocumentID> { inbox.changedSinceReading }
    var inboxCursor: DocumentListSelection<ReviewInboxRowItem> { inbox.inboxCursor }
    var visibleInbox: [ReviewInboxRowItem] { inbox.visibleInbox }
    var currentSubmission: ReviewInboxRowItem? { inbox.currentSubmission }
    var readerReviewReceipt: ReviewInboxRowItem? { inbox.readerReviewReceipt }
    var inboxReviewReceipt: ReviewInboxRowItem? { inbox.inboxReviewReceipt }
    var nextInboxTarget: ReviewInboxRowItem? { inbox.nextInboxTarget }
    public var reviewInboxCounts: ReviewInboxPresentationCounts { inbox.counts }

    var showsInboxRow: Bool { isReviewInboxSelected || inbox.sidebarCounts.needsReview > 0 }

    func recordInboxDecision(_ result: ReviewActionResult) { inbox.recordInboxDecision(result) }
    func inboxDecisionAnnouncement(for entry: ReviewInboxRowItem) -> String? { inbox.inboxDecisionAnnouncement(for: entry) }

    public func selectReviewInbox() {
        middlePane = .reviewInbox
        Task { [weak self] in
            await self?.refreshReviewInboxFromStore()
        }
    }

    public func refreshReviewInboxFromStore() async {
        await refreshReviewInboxFromStore(affected: nil)
    }

    func refreshReviewInboxFromStore(affected: Set<DocumentID>?) async {
        guard await inbox.refresh(libraries: { libraries }, offlineIDs: { offlineLibraryIDs }, affected: affected) else { return }
        if let currentDocumentID, inbox.lastRefreshIDs?.contains(currentDocumentID) != false {
            await refreshCurrentDocumentReviewState(for: currentDocumentID)
        }
    }

    func refreshCurrentDocumentReviewState(for documentID: DocumentID) async {
        guard let reviewInboxStore else {
            if currentDocumentReviewState != nil {
                currentDocumentReviewState = nil
                await documentReview.refresh()
            }
            return
        }
        let state = await reviewInboxStore.documentState(for: documentID)
        guard currentDocumentID == documentID else { return }
        let changed = (currentDocumentReviewState != state)
        currentDocumentReviewState = state
        if sourceEditor.isEditing { sourceEditor.session.dismissReloadNotice(ifRead: state) }
        if changed {
            await documentReview.refresh()
        }
    }

    func rescanForInbox(_ libraryID: UUID) async {
        guard library(for: libraryID) != nil else { return }
        _ = await changeMonitor.rescan(libraryID: libraryID, forceFullHash: false)
    }

    func reportReadError(_ error: Error) {
        CrashReporting.record(error, operation: "review_store.mark_read")
        let message = "Could not record read state: \(error.localizedDescription)"
        reviewStoreErrorMessage = message
        showBanner(message, kind: .warning)
    }

    private var inboxActions: ReviewInboxActions? {
        guard let reviewInboxStore else { return nil }
        return ReviewInboxActions(store: reviewInboxStore, refresh: refreshReviewInboxFromStore,
                                  record: recordInboxDecision, rescan: rescanForInbox,
                                  banner: { self.showBanner($0, kind: $1) })
    }

    public func markInboxEntryReviewed(_ entry: ReviewInboxRowItem) {
        Task { [weak self] in
            await self?.inboxActions?.apply(.review, id: entry.documentID, target: entry.target, title: entry.title)
        }
    }

    public func reopenInboxEntryReview(_ entry: ReviewInboxRowItem) {
        Task { [weak self] in
            await self?.inboxActions?.apply(.reopen, id: entry.documentID, target: entry.target, title: entry.title)
        }
    }

    public func markInboxEntriesReviewed(_ entries: [ReviewInboxRowItem]) {
        Task { [weak self] in await self?.inboxActions?.reviewPending(entries) }
    }

    public func markCurrentDocumentReviewed(_ displayed: ReviewDocumentState? = nil) {
        guard let state = displayed ?? currentDocumentReviewState, let id = currentDocumentID,
              state.id == id, state.currentRevision == currentDocumentRevision else { return }
        Task { [weak self] in
            await self?.inboxActions?.apply(.review, id: id, target: state.inboxTarget, title: id.fileName)
        }
    }

    public func refreshReviewInbox() {
        let generation = monitoringGeneration
        inbox.startRefresh(ready: ensureMonitoringEventLoopStarted(), monitor: changeMonitor, libraryIDs: libraries.map(\.id),
                           isCurrent: { [weak self] in self?.monitoringGeneration == generation },
                           registration: { [weak self] id in
                               guard let self, self.blockedMismatchedRootByLibrary[id] == nil, let library = self.library(for: id) else { return nil }
                               return (library, self.libraryBaselines[id])
                           },
                           isRegistered: { [weak self] in self?.library(for: $0) != nil },
                           drain: { [weak self] in _ = await self?.consumePendingMCPReviewRequests(forLibraryID: nil) },
                           refresh: { [weak self] in await self?.refreshReviewInboxFromStore() })
    }
}
