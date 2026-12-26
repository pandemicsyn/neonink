import AppKit
import Foundation
import NeonInkCore
import NeonInkKit
import NeonInkRendering
import Observation
import OSLog

// MARK: - DocumentReviewController

/// Focused `@MainActor` coordinator bridging `ReviewInspectorView`, `PassageSelectionController`,
/// `PrivateNoteStore`, `SharedCommentStore`, `RevisionReviewStore`, and `ReviewInboxStore`.
@MainActor
@Observable
public final class DocumentReviewController {
    private static let maxCompletedOperationHistory = 64
    private static let maxTrackedSelections = 8
    private static let maxAmbiguousCandidateHighlights = 8

    // MARK: - Public Observable State

    public private(set) var state: ReviewInspectorState = .empty
    public var comparison: ReviewBaselineSheet?
    private(set) var undoableHighlight: ReviewAnnotationTarget?
    @ObservationIgnored private var draftAnchor: TextQuoteAnchor?

    func dismissHighlightReceipt() { undoableHighlight = nil }

    func undoHighlight() {
        guard let target = undoableHighlight, let key = activeDocumentKey,
              cachedPrivateNotes.contains(where: { $0.id == target.id && $0.body.isEmpty }) else { return }
        undoableHighlight = nil
        send(.deleteAnnotation(operationID: UUID(), documentID: key, target: target))
    }

    // MARK: - Private Coordination State

    @ObservationIgnored private weak var store: AppStore?
    @ObservationIgnored private weak var observedPassageController: PassageSelectionController?
    @ObservationIgnored private var passageEventHandlerID: UUID?

    @ObservationIgnored private var sessionGeneration: UInt64 = 0
    @ObservationIgnored private var refreshGeneration: UInt64 = 0
    @ObservationIgnored private var highlightGeneration: UInt64 = 0

    @ObservationIgnored private var activeDocumentID: DocumentID?
    @ObservationIgnored private var activeDocumentKey: String?
    @ObservationIgnored private var activeRevisionToken: ReviewRevisionToken?
    @ObservationIgnored private var lastVerifiedDiskRevision: VerifiedDiskRevision?
    @ObservationIgnored private var wasReviewVisible = false
    @ObservationIgnored private var publishedSurfacePending = false
    @ObservationIgnored private var awaitingRenderedMarkdownRefresh = false

    @ObservationIgnored var agentFeedbackDebounceDuration: Duration = .milliseconds(50)
    @ObservationIgnored var onPerformRefreshForTesting: (@MainActor () -> Void)?
    @ObservationIgnored var afterCommitBeforeSessionCheckForTesting: (@MainActor (UUID) async -> Void)?

    @ObservationIgnored var diskVerifier: @Sendable (
        DocumentID,
        LibraryRecord,
        String
    ) async -> LiveDiskVerificationResult = { documentID, library, expectedRevision in
        await DocumentReviewDiskVerifier.verifyOffMain(
            documentID: documentID,
            in: library,
            expectedRevision: expectedRevision
        )
    }

    @ObservationIgnored private var selectedAnnotation: ReviewAnnotationTarget?

    /// Keep only the last successful surface and anchors still in the current document.
    private struct ResolutionSurface: Equatable {
        let documentID: DocumentID
        let revision: String
        let surface: AnchorSurfaceKind?
        let generation: UInt64
        let truncated: Bool
        let rendered: NSAttributedString?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.documentID == rhs.documentID && lhs.revision == rhs.revision &&
                lhs.surface == rhs.surface && lhs.generation == rhs.generation &&
                lhs.truncated == rhs.truncated && lhs.rendered === rhs.rendered
        }
    }

    @ObservationIgnored private var resolutionSurface: ResolutionSurface?
    @ObservationIgnored private var resolvedInputs: [ReviewAnnotationTarget: TextQuoteAnchor] = [:]
    @ObservationIgnored private var resolvedAnchors: [ReviewAnnotationTarget: ResolvedAnnotationAnchor] = [:]
    @ObservationIgnored private var cachedPrivateNotes: [PrivateNote] = []
    @ObservationIgnored private var cachedSharedThreads: [SharedCommentThread] = []
    @ObservationIgnored private var lastAppliedHighlights: [PassageHighlight] = []
    @ObservationIgnored private var lastAppliedHighlightPassageGeneration: UInt64?

    @ObservationIgnored private var inFlightOperationIDs: Set<UUID> = []
    @ObservationIgnored private var pendingAnnotationWrites: Set<UUID> = []
    @ObservationIgnored private var completedOperationOrder: [UUID] = []
    @ObservationIgnored private var completedOperationIDs: Set<UUID> = []
    @ObservationIgnored private var commentBaselineWarning: String?
    @ObservationIgnored private var activeFailure: ReviewInspectorFailure?

    @ObservationIgnored private var trackedSelectionOrder: [String] = []
    @ObservationIgnored private var trackedSelections: [String: TrackedSelection] = [:]

    @ObservationIgnored private var activeRefreshTaskID: UInt64 = 0
    @ObservationIgnored private var activeRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var highlightSyncTask: Task<Void, Never>?
    @ObservationIgnored private var actionTasks: [UUID: Task<Void, Never>] = [:]

    private struct VerifiedDiskRevision: Equatable {
        let documentID: DocumentID
        let revision: String
        let generation: UInt64
    }

    private struct TrackedSelection: Equatable {
        let selectionID: String
        let documentID: DocumentID
        let documentKey: String
        let revision: ReviewRevisionToken
        let passageGeneration: UInt64
        let surface: PassageSurfaceKind
        let utf16Range: NSRange?
        let previewText: String
    }

    private struct VerifiedContext {
        let documentID: DocumentID
        let documentKey: String
        let loaded: LoadedDocument
        let library: LibraryRecord
        let liveRevision: String
        let reviewState: ReviewDocumentState?
        let authority: DocumentRevisionAuthority?
    }

    private enum VerificationOutcome<Value> {
        case success(Value)
        case failure(String)
    }

    // MARK: - Lifecycle

    public init(store: AppStore) {
        self.store = store
        let passageSelection = store.passageSelection
        self.observedPassageController = passageSelection
        self.passageEventHandlerID = passageSelection.addEventHandler { [weak self] event in
            self?.handlePassageEvent(event)
        }
    }

    isolated deinit {
        if let id = passageEventHandlerID {
            observedPassageController?.removeEventHandler(id)
        }
        cancelTasks(includeActiveRefreshTask: true)
        actionTasks.removeAll()
    }

    // MARK: - Public Fixed Contract

    public func send(_ action: ReviewInspectorAction) {
        switch action {
        case .showCorruptedFile(let recovery):
            launchUnkeyedAction { [weak self] in
                guard let self, let store, state.recoveryByWarning.values.contains(recovery) else { return }
                let url = switch recovery {
                case .privateNotes: await store.privateNoteStore.corruptedFileForFinder()
                case .sharedComments: await store.sharedCommentStore.corruptedFileForFinder()
                }
                guard let url, !Task.isCancelled, state.recoveryByWarning.values.contains(recovery) else { return }
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }

        case .dismissError(let failureID):
            if activeFailure?.id == failureID {
                activeFailure = nil
                publish()
            }

        case .compareWithBaseline(let documentID, let baselineID, let currentRevision):
            if let document = state.document, document.documentID == documentID,
               document.version.currentRevision == currentRevision, let pinned = document.version.baseline,
               baselineID == nil || baselineID == pinned.id, pinned.revision.revision == currentRevision.revision {
                store?.selectInspector(.review)
                return
            }
            launchUnkeyedAction { [weak self] in
                await self?.performCompareWithBaseline(baselineID: baselineID,
                                                       documentKey: documentID,
                                                       expectedRevision: currentRevision)
            }

        case .selectBaseline(let operationID, let documentID, let baselineID):
            launchOperation(operationID) { [weak self] in
                await self?.performSelectBaseline(
                    operationID: operationID,
                    documentKey: documentID,
                    baselineID: baselineID
                )
            }

        case .advanceBaselineToCurrent(let operationID, let documentID, let revision):
            launchOperation(operationID) { [weak self] in
                await self?.runVersionAction(.revision(.advance),
                                             operationID: operationID,
                                             documentKey: documentID,
                                             expectedRevision: revision)
            }

        case .approveCurrentRevision(let operationID, let documentID, let revision):
            launchOperation(operationID) { [weak self] in
                await self?.runVersionAction(.revision(.approve),
                                             operationID: operationID,
                                             documentKey: documentID,
                                             expectedRevision: revision)
            }

        case .revokeApproval(let operationID, let documentID, let revision):
            launchOperation(operationID) { [weak self] in
                await self?.runVersionAction(.revision(.revoke),
                                             operationID: operationID,
                                             documentKey: documentID,
                                             expectedRevision: revision)
            }

        case .markRevisionRead(let operationID, let documentID, let revision):
            launchOperation(operationID) { [weak self] in
                await self?.runVersionAction(.read,
                                             operationID: operationID,
                                             documentKey: documentID,
                                             expectedRevision: revision)
            }

        case .markInboxReviewed(let operationID, let documentID, let revision):
            launchOperation(operationID) { [weak self] in
                await self?.runVersionAction(.review,
                                             operationID: operationID,
                                             documentKey: documentID,
                                             expectedRevision: revision)
            }

        case .reopenInboxReview(let operationID, let documentID, let revision):
            launchOperation(operationID) { [weak self] in
                await self?.runVersionAction(.reopen,
                                             operationID: operationID,
                                             documentKey: documentID,
                                             expectedRevision: revision)
            }

        case .createAnnotation(let request):
            launchOperation(request.operationID) { [weak self] in
                await self?.performCreateAnnotation(request)
            }

        case .editPrivateNote(let request):
            if request.noteID == undoableHighlight?.id { undoableHighlight = nil }
            launchOperation(request.operationID) { [weak self] in
                await self?.performEditPrivateNote(request)
            }

        case .replyToThread(let request):
            launchOperation(request.operationID) { [weak self] in
                await self?.performReplyToThread(request)
            }

        case .setThreadResolved(let operationID, let documentID, let threadID, let isResolved):
            launchOperation(operationID) { [weak self] in
                await self?.performSetThreadResolved(
                    operationID: operationID,
                    documentKey: documentID,
                    threadID: threadID,
                    isResolved: isResolved
                )
            }

        case .navigateToAnnotation(let documentID, let target):
            launchUnkeyedAction { [weak self] in
                await self?.performNavigateToAnnotation(
                    documentKey: documentID,
                    target: target
                )
            }

        case .reattachAnnotation(let request):
            if request.target == undoableHighlight { undoableHighlight = nil }
            launchOperation(request.operationID) { [weak self] in
                await self?.performReattachAnnotation(request)
            }

        case .deleteAnnotation(let operationID, let documentID, let target):
            if target == undoableHighlight { undoableHighlight = nil }
            launchOperation(operationID) { [weak self] in
                await self?.performDeleteAnnotation(
                    operationID: operationID,
                    documentKey: documentID,
                    target: target
                )
            }
        }
    }

    public func refresh() async {
        await refresh(forceLiveDiskVerification: false)
    }

    /// The inspector can be hidden and shown without a snapshot or a controller refresh
    /// in between. An edit while hidden must invalidate the previous verification.
    func reviewDidBecomeVisible() async {
        await refresh(forceLiveDiskVerification: true)
    }

    private func refresh(forceLiveDiskVerification: Bool) async {
        guard !Task.isCancelled else { return }
        activeRefreshTaskID &+= 1
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        await performRefresh(forceLiveDiskVerification: forceLiveDiskVerification)
    }

    func handleRenderedMarkdownReady(
        documentID: DocumentID,
        contentRevision: String,
        renderedDocument: RenderedMarkdownDocument
    ) {
        guard let store,
              store.currentDocumentID == documentID,
              let loaded = store.loadedDocument,
              loaded.id == documentID,
              loaded.contentRevision == contentRevision,
              !store.isRenderingDocument,
              let freshRendered = store.currentRenderedDocument(for: loaded),
              freshRendered.attributedString === renderedDocument.attributedString else {
            return
        }

        guard awaitingRenderedMarkdownRefresh else {
            return
        }

        awaitingRenderedMarkdownRefresh = false
        scheduleCoalescedRefresh()
    }

    func handleAgentFeedbackChange(for documentID: DocumentID) {
        guard let store,
              store.currentDocumentID == documentID else {
            return
        }
        scheduleCoalescedRefresh(
            debounce: agentFeedbackDebounceDuration
        )
    }

    private func revisionWarning(_ message: String, action: () async throws -> RevisionReviewRejection?) async -> String? {
        let detail: String
        do {
            guard let rejection = try await action() else { return nil }
            detail = DocumentReviewFormatting.rejectionMessage(rejection)
        } catch {
            detail = error.localizedDescription
        }
        Logger(subsystem: "NeonInk", category: "Review").error("\(message, privacy: .public) \(detail, privacy: .private)")
        return "\(message). \(detail)"
    }

    private func performRefresh(
        forceLiveDiskVerification: Bool = false
    ) async {
        guard let store else {
            reset()
            return
        }

        guard let docID = store.currentDocumentID else {
            reset()
            return
        }

        if activeDocumentID != nil && activeDocumentID != docID {
            resetSessionState(cancelActiveRefreshTask: false)
        }

        guard let loaded = store.loadedDocument, loaded.id == docID else {
            activeDocumentID = docID
            activeDocumentKey = DocumentReviewFormatting.documentKey(for: docID)
            refreshGeneration &+= 1
            activeRevisionToken = nil
            draftAnchor = nil
            invalidateHighlightSync()
            lastVerifiedDiskRevision = nil
            resolutionSurface = nil
            resolvedInputs = [:]
            resolvedAnchors = [:]
            awaitingRenderedMarkdownRefresh = false
            clearTrackedSelections()
            selectedAnnotation = nil
            publishedSurfacePending = false
            publish { $0 = ReviewInspectorState(isLoading: store.isLoadingDocument) }
            return
        }

        let previousRevision = activeRevisionToken?.revision
        if previousRevision != nil && previousRevision != loaded.contentRevision {
            activeRevisionToken = nil
            draftAnchor = nil
            publishedSurfacePending = false
            awaitingRenderedMarkdownRefresh = false
            invalidateHighlightSync()
            clearTrackedSelections()
            resolutionSurface = nil
            resolvedInputs = [:]
            resolvedAnchors = [:]
            lastAppliedHighlights = []
            lastAppliedHighlightPassageGeneration = nil
            lastVerifiedDiskRevision = nil
        }

        activeDocumentID = docID
        let docKey = DocumentReviewFormatting.documentKey(for: docID)
        activeDocumentKey = docKey

        refreshGeneration &+= 1
        onPerformRefreshForTesting?()
        let expectedSession = sessionGeneration
        let expectedRefresh = refreshGeneration
        let loadedRevision = loaded.contentRevision
        func stillCurrent() -> Bool {
            isRefreshCurrent(session: expectedSession, refresh: expectedRefresh, documentID: docID, loadedRevision: loadedRevision)
        }
        let hadNonAvailableStateForSameRevision =
            state.document?.documentID == docKey
                && activeRevisionToken?.revision == loadedRevision
                && state.document?.availability.isAvailable == false

        // Invalidate before the first suspension. A newer refresh may take over
        // while we wait for the Inbox, and must not reuse the previous check.
        if forceLiveDiskVerification { lastVerifiedDiskRevision = nil }
        defer {
            // Only the newest refresh owns the spinner. A published document
            // can still be waiting for its text surface after refresh ends.
            if sessionGeneration == expectedSession, refreshGeneration == expectedRefresh, state.isLoading != publishedSurfacePending {
                publish { $0.isLoading = publishedSurfacePending }
            }
        }

        // Show loading indicator without erasing an already displayed context for the same document.
        publish {
            if $0.document?.documentID != docKey || $0.document?.version.currentRevision.revision != loadedRevision { $0 = .empty }
            $0.isLoading = true
        }

        guard let review = await verifyRefresh(
            store: store, loaded: loaded, force: forceLiveDiskVerification || hadNonAvailableStateForSameRevision,
            stillCurrent: stillCurrent
        ), stillCurrent() else { return }

        guard let history = await refreshHistory(store: store, loaded: loaded, review: review, stillCurrent: stillCurrent),
              stillCurrent() else { return }

        let expectedSurface = DocumentReviewFormatting.expectedPassageSurface(
            presentationMode: store.presentationMode, format: loaded.format
        )
        guard let annotations = await resolveAnnotations(
            store: store, loaded: loaded, expectedSurface: expectedSurface,
            warnings: history.warnings, stillCurrent: stillCurrent
        ), stillCurrent() else { return }

        publishReview(store: store, loaded: loaded, review: review, revisionSnapshot: history.snapshot,
                      annotations: annotations, expectedSurface: expectedSurface)
    }

    private struct RefreshReview {
        let state: ReviewDocumentState?
        let verification: ReviewPresentationMapper.Verification
        let activeAtVerification: Bool
    }

    private func verifyRefresh(
        store: AppStore, loaded: LoadedDocument, force: Bool, stillCurrent: () -> Bool
    ) async -> RefreshReview? {
        let docID = loaded.id
        let loadedRevision = loaded.contentRevision
        // Fetch authoritative ReviewDocumentState from ReviewInboxStore (never trusting stale cache alone).
        let freshReviewState: ReviewDocumentState?
        if let reviewInboxStore = store.reviewInboxStore {
            freshReviewState = await reviewInboxStore.documentState(for: docID)
        } else {
            freshReviewState = nil
        }

        guard stillCurrent() else { return nil }

        let library = store.library(for: docID.libraryID)
        let isOffline = store.offlineLibraryIDs.contains(docID.libraryID)
        // Verify live disk bytes off MainActor during active review or explicit recovery,
        // reusing a verified revision only for refreshes. Mutations always verify independently.
        let visible = isReviewInspectorVisible(store: store)
        let isReviewActive = visible
            || (freshReviewState?.isPendingInInbox == true)
        let generation = freshReviewState?.revisionGeneration ?? 0
        let requested = VerifiedDiskRevision(documentID: docID, revision: loadedRevision, generation: generation)
        let shouldVerifyLiveDisk = force
            || (isReviewActive && lastVerifiedDiskRevision != requested)
            || (visible && !wasReviewVisible)

        let diskVerification: LiveDiskVerificationResult
        if let library, !isOffline {
            if shouldVerifyLiveDisk {
                let verified = await diskVerifier(docID, library, loadedRevision)
                guard stillCurrent() else { return nil }
                if case .matches(let liveRevision) = verified {
                    lastVerifiedDiskRevision = VerifiedDiskRevision(documentID: docID, revision: liveRevision, generation: generation)
                } else {
                    lastVerifiedDiskRevision = nil
                }
                diskVerification = verified
            } else {
                diskVerification = .matches(revision: loadedRevision)
            }
        } else if isOffline {
            lastVerifiedDiskRevision = nil
            let name = library?.displayName ?? "selected library"
            diskVerification = .unavailable(reason: "Library “\(name)” is currently offline.")
        } else {
            lastVerifiedDiskRevision = nil
            diskVerification = .unavailable(reason: "This document’s library is no longer registered.")
        }

        wasReviewVisible = visible
        // Determine document availability and whether ReviewInboxStore authority matches live disk bytes.
        let verification = ReviewPresentationMapper.evaluateDocumentAvailability(
            diskVerification: diskVerification,
            loadedRevision: loadedRevision,
            reviewState: freshReviewState
        )

        return RefreshReview(state: freshReviewState, verification: verification, activeAtVerification: isReviewActive)
    }

    private func refreshHistory(
        store: AppStore, loaded: LoadedDocument, review: RefreshReview, stillCurrent: () -> Bool
    ) async -> (snapshot: DocumentRevisionReviewSnapshot?, warnings: [String])? {
        let docID = loaded.id
        let freshReviewState = review.state
        let (availability, authoritySynced, _, currentAuthority) = review.verification
        // Synchronize RevisionReviewStore observation for tracked docs only, and pin baseline
        // on actual review start without persisting untracked passive reads or prewriting twice.
        var warnings: [String] = []
        var revisionSnapshot: DocumentRevisionReviewSnapshot?
        if let revisionReviewStore = store.revisionReviewStore,
           let freshReviewState {
            let isTracked = await revisionReviewStore.hasTrackedRecord(for: docID)

            guard stillCurrent() else { return nil }

            let shouldPinBaseline = availability.isAvailable
                && authoritySynced
                && currentAuthority != nil
                && review.activeAtVerification
                && shouldPinBaselineOnReviewStart(store: store, reviewState: freshReviewState)

            var hasExistingBaseline = false

            if isTracked {
                if freshReviewState.presence != .present {
                    if let warning = await revisionWarning("Could not update revision history", action: {
                        try await revisionReviewStore.observeDocumentState(freshReviewState).rejection
                    }) { warnings.append(warning) }

                    guard stillCurrent() else { return nil }
                } else if authoritySynced {
                    let existingSnapshot = await revisionReviewStore.reviewSnapshot(for: freshReviewState)

                    guard stillCurrent() else { return nil }

                    let isDeletedTombstone: Bool = {
                        if case .documentUnavailable(.deleted) = existingSnapshot.approvalStatus {
                            return true
                        }
                        return false
                    }()
                    hasExistingBaseline = !isDeletedTombstone && existingSnapshot.baseline != nil

                    if isDeletedTombstone || !shouldPinBaseline || hasExistingBaseline {
                        if let warning = await revisionWarning("Could not update revision history", action: {
                            try await revisionReviewStore.observeDocumentState(freshReviewState).rejection
                        }) { warnings.append(warning) }

                        guard stillCurrent() else { return nil }
                    }
                }
            }

            if shouldPinBaseline, !hasExistingBaseline, let currentAuthority {
                let baselineSource: String? = loaded.isTruncatedExcerpt ? nil : loaded.sourceText
                if let warning = await revisionWarning("Couldn’t save this version for comparison", action: {
                    try await revisionReviewStore.captureBaselineIfNeeded(
                        for: freshReviewState,
                        expected: currentAuthority,
                        sourceText: baselineSource,
                        trigger: .reviewStarted
                    ).rejection
                }) { warnings.append(warning) }

                guard stillCurrent() else { return nil }
            }

            revisionSnapshot = await revisionReviewStore.reviewSnapshot(for: freshReviewState)
        }

        guard stillCurrent() else { return nil }

        return (revisionSnapshot, warnings)
    }

    private struct RefreshAnnotations {
        let notes: [PrivateNote]
        let threads: [SharedCommentThread]
        let surface: ResolutionSurface?
        let inputs: [ReviewAnnotationTarget: TextQuoteAnchor]
        let resolutions: [ReviewAnnotationTarget: ResolvedAnnotationAnchor]
        let pending: Bool
        let needsRenderedMarkdown: Bool
        let warnings: [String]
        let recovery: [Int: ReviewStorageRecovery]
    }

    private func resolveAnnotations(
        store: AppStore, loaded: LoadedDocument, expectedSurface: PassageSurfaceKind?,
        warnings: [String], stillCurrent: () -> Bool
    ) async -> RefreshAnnotations? {
        var warnings = warnings
        let docID = loaded.id
        let loadedRevision = loaded.contentRevision
        let anchorSurface = expectedSurface.flatMap(DocumentReviewFormatting.anchorSurface(for:))
        // Load private notes and shared threads strictly for this single documentID (off MainActor actors).
        var recoveryByWarning: [Int: ReviewStorageRecovery] = [:]
        let privateNotes: [PrivateNote]
        do {
            privateNotes = try await store.privateNoteStore.notes(for: docID)
        } catch {
            privateNotes = cachedPrivateNotes
            if error as? AnnotationStoreError == .corruptedStorage,
               await store.privateNoteStore.hasRegularStorageFile {
                recoveryByWarning[warnings.count] = .privateNotes
                warnings.append("Could not read private notes.")
            } else {
                warnings.append("Could not load private notes. \(error.localizedDescription)")
            }
        }

        guard stillCurrent() else { return nil }
        let sharedThreads: [SharedCommentThread]
        do {
            sharedThreads = try await store.sharedCommentStore.threads(for: docID)
        } catch {
            sharedThreads = cachedSharedThreads
            if error as? AnnotationStoreError == .corruptedStorage,
               await store.sharedCommentStore.hasRegularStorageFile {
                recoveryByWarning[warnings.count] = .sharedComments
                warnings.append("Could not read shared comments.")
            } else {
                warnings.append("Could not load shared comments. \(error.localizedDescription)")
            }
        }

        guard stillCurrent() else { return nil }

        // Gather visible text and resolve anchors off MainActor only when annotations exist.
        let inputs: [AnnotationResolutionInput] =
            privateNotes.map {
                AnnotationResolutionInput(
                    target: ReviewAnnotationTarget(id: $0.id, kind: .privateNote),
                    anchor: $0.anchor
                )
            }
            + sharedThreads.map {
                AnnotationResolutionInput(
                    target: ReviewAnnotationTarget(id: $0.id, kind: .sharedComment),
                    anchor: $0.anchor
                )
            }

        let bridge = store.passageSelection
        let surfaceKey = ResolutionSurface(documentID: docID, revision: loadedRevision, surface: anchorSurface,
                                           generation: bridge.documentGeneration, truncated: loaded.isTruncatedExcerpt,
                                           rendered: currentRenderedDocument(for: loaded, in: store)?.attributedString)
        let canReuse = resolutionSurface == surfaceKey &&
            (expectedSurface != .isolatedHTML || (bridge.isReady && bridge.activeSurface == .isolatedHTML))
        var resolutions: [ReviewAnnotationTarget: ResolvedAnnotationAnchor] = [:]
        var isSurfacePending = false
        var cacheable = !inputs.isEmpty
        let unresolved = inputs.filter { input in
            guard canReuse, resolvedInputs[input.target] == input.anchor, let result = resolvedAnchors[input.target] else { return true }
            resolutions[input.target] = result
            return false
        }
        if !unresolved.isEmpty {
            let visibleTextResolution = await resolveVisibleTextForActiveSurface(
                store: store,
                loaded: loaded,
                expectedSurface: expectedSurface,
                anchorSurface: anchorSurface
            )

            guard stillCurrent() else { return nil }

            switch visibleTextResolution {
            case .ready(let surface, let visibleText, let fallbackSurface, let fallbackText, let headings):
                let fresh = await DocumentReviewAnchorEngine.resolveBatchOffMain(
                    inputs: unresolved,
                    activeSurface: surface,
                    visibleText: visibleText,
                    fallbackSurface: fallbackSurface,
                    fallbackVisibleText: fallbackText,
                    revision: loadedRevision,
                    headings: headings
                )
                resolutions.merge(fresh) { _, new in new }
            case .pendingSurface:
                resolutions = [:]
                isSurfacePending = true
                cacheable = false
            case .unavailable(let detail):
                cacheable = false
                for input in inputs {
                    resolutions[input.target] = ResolvedAnnotationAnchor(resolution: .missing, status: .missing(detail: detail), navigableRange: nil)
                }
            }
            guard stillCurrent() else { return nil }
        }

        guard expectedSurface == DocumentReviewFormatting.expectedPassageSurface(
                  presentationMode: store.presentationMode, format: loaded.format
              ), surfaceKey.generation == bridge.documentGeneration,
              surfaceKey.rendered === currentRenderedDocument(for: loaded, in: store)?.attributedString else {
            scheduleCoalescedRefresh()
            return nil
        }

        // Keep the published render request alive until a replacement actually commits.
        let needsRenderedMarkdown = (expectedSurface == .renderedMarkdown && isSurfacePending)
            || (expectedSurface == .markdownSource && surfaceKey.rendered == nil
                && loaded.canRenderRichMarkdown && !loaded.isTruncatedExcerpt
                && (store.isRenderingDocument || isRenderedDocumentStale(for: loaded, in: store))
                && inputs.contains { $0.anchor.surface == .renderedMarkdown })
        return RefreshAnnotations(
            notes: privateNotes, threads: sharedThreads, surface: cacheable ? surfaceKey : nil,
            inputs: cacheable ? Dictionary(inputs.map { ($0.target, $0.anchor) }, uniquingKeysWith: { _, new in new }) : [:],
            resolutions: resolutions, pending: isSurfacePending, needsRenderedMarkdown: needsRenderedMarkdown, warnings: warnings, recovery: recoveryByWarning
        )
    }

    /// Commit the revision, navigation cache, selection and inspector together without suspension.
    private func publishReview(
        store: AppStore, loaded: LoadedDocument, review: RefreshReview,
        revisionSnapshot: DocumentRevisionReviewSnapshot?, annotations: RefreshAnnotations,
        expectedSurface: PassageSurfaceKind?
    ) {
        let docID = loaded.id
        let docKey = DocumentReviewFormatting.documentKey(for: docID)
        let anchorSurface = expectedSurface.flatMap(DocumentReviewFormatting.anchorSurface(for:))
        var warnings = annotations.warnings
        activeRevisionToken = review.verification.revisionToken
        awaitingRenderedMarkdownRefresh = annotations.needsRenderedMarkdown
        resolutionSurface = annotations.surface
        resolvedInputs = annotations.inputs
        cachedPrivateNotes = annotations.notes
        cachedSharedThreads = annotations.threads

        if let selected = selectedAnnotation {
            let stillExists = annotations.notes.contains { $0.id == selected.id && selected.kind == .privateNote }
                || annotations.threads.contains { $0.id == selected.id && selected.kind == .sharedComment }
            if !stillExists {
                selectedAnnotation = nil
            }
        }

        resolvedAnchors = annotations.resolutions
        if let first = resolvedAnchors.values.first, case .unavailable(let detail) = first.status {
            warnings.append(detail)
        }

        if revisionSnapshot?.baseline != nil { commentBaselineWarning = nil }
        if let commentBaselineWarning, !warnings.contains(commentBaselineWarning) {
            warnings.append(commentBaselineWarning)
        }

        // Build immutable presentation state and publish.
        let documentContext = ReviewPresentationMapper.buildDocumentContext(
            store: store,
            loaded: loaded,
            verification: review.verification,
            reviewState: review.state,
            revisionSnapshot: revisionSnapshot,
            privateNotes: annotations.notes,
            sharedThreads: annotations.threads,
            resolutions: annotations.resolutions,
            isSurfacePending: annotations.pending,
            anchorSurface: anchorSurface
        )

        let syncedSelection = buildSelectionContext(
            from: store.passageSelection.selectionSummary,
            store: store,
            docID: docID,
            docKey: docKey,
            loaded: loaded,
            revisionToken: review.verification.revisionToken,
            availability: review.verification.availability,
            expectedSurface: expectedSurface,
            anchorSurface: anchorSurface
        )

        publishedSurfacePending = annotations.pending
        publish {
            $0.document = documentContext
            $0.currentSelection = syncedSelection
            $0.isLoading = annotations.pending
            $0.storageWarnings = warnings
            $0.recoveryByWarning = annotations.recovery
        }

        // Sync highlights on the active reader surface (skipping redundant repaints).
        syncHighlightsIfReady(store: store, loaded: loaded, expectedSurface: expectedSurface)
    }

    public func reset() {
        resetSessionState(cancelActiveRefreshTask: true)
    }

    private func resetSessionState(cancelActiveRefreshTask: Bool) {
        undoableHighlight = nil
        draftAnchor = nil
        sessionGeneration &+= 1
        refreshGeneration &+= 1
        highlightGeneration &+= 1
        cancelTasks(includeActiveRefreshTask: cancelActiveRefreshTask)

        commentBaselineWarning = nil
        wasReviewVisible = false
        publishedSurfacePending = false
        activeDocumentID = nil
        activeDocumentKey = nil
        activeRevisionToken = nil
        lastVerifiedDiskRevision = nil
        awaitingRenderedMarkdownRefresh = false

        selectedAnnotation = nil
        resolutionSurface = nil
        resolvedInputs = [:]
        resolvedAnchors = [:]
        cachedPrivateNotes = []
        cachedSharedThreads = []
        lastAppliedHighlights = []
        lastAppliedHighlightPassageGeneration = nil

        // An annotation write may already have committed. Keep its composer locked
        // until the write reports success or unwinds after cancellation.
        inFlightOperationIDs.formIntersection(pendingAnnotationWrites)
        activeFailure = nil
        clearTrackedSelections()

        comparison = nil
        publish { $0 = .empty }
    }

    public func dismissComparison() {
        comparison = nil
    }

    // MARK: - Internal Test Helper

    /// Awaits any in-flight refresh, action, or highlight tasks started by this controller.
    func waitForPendingTasks() async {
        while activeRefreshTask != nil || highlightSyncTask != nil || !actionTasks.isEmpty {
            let refresh = activeRefreshTask
            let highlight = highlightSyncTask
            let actions = Array(actionTasks.values)
            await refresh?.value
            await highlight?.value
            for task in actions {
                await task.value
            }
        }
    }

    // MARK: - Passage Bridge Events (Lightweight / O(1) on Selection Drags)

    private func handlePassageEvent(_ event: PassageBridgeEvent) {
        guard let store else { return }

        switch event {
        case .selectionChanged(let summary):
            // Strictly O(1): never capture snapshots, never scan the document, never hit disk or actors.
            updateSelectionFromSummary(summary, store: store)

        case .selectionCleared(let generation):
            pruneTrackedSelections(olderThanOrEqualTo: generation)
            if state.currentSelection != nil {
                publish { $0.currentSelection = nil }
            }

        case .surfaceReset(let generation, _):
            invalidateHighlightSync()
            pruneTrackedSelections(olderThanOrEqualTo: generation)
            resolutionSurface = nil
            lastAppliedHighlights = []
            lastAppliedHighlightPassageGeneration = nil
            if state.currentSelection != nil {
                publish { $0.currentSelection = nil }
            }

        case .surfaceReady(let surface, _, let documentURL, let contentRevision):
            guard let docID = store.currentDocumentID,
                  let loaded = store.loadedDocument,
                  loaded.id == docID,
                  let expectedSurface = DocumentReviewFormatting.expectedPassageSurface(
                      presentationMode: store.presentationMode,
                      format: loaded.format
                  ),
                  surface == expectedSurface,
                  bridgeIdentityMatches(
                      surface: surface,
                      documentURL: documentURL,
                      contentRevision: contentRevision,
                      loaded: loaded,
                      expectedSurface: expectedSurface
                  ) else {
                return
            }
            lastAppliedHighlights = []
            lastAppliedHighlightPassageGeneration = nil
            scheduleCoalescedRefresh()

        case .selectionActionRequested(let intent, let summary):
            guard intent != .research else { return }
            updateSelectionFromSummary(summary, store: store)
            guard !store.sourceEditor.isEditing, let selection = state.activeSelectionForCurrentDocument else { return }
            if intent == .highlight {
                guard state.document?.canCreatePrivateNote == true else { return }
                send(.createAnnotation(.init(operationID: UUID(), documentID: selection.documentID,
                                             revision: selection.revision, selectionID: selection.selectionID,
                                             audience: .privateNote, body: "")))
            } else {
                store.isDistractionFree = false
                store.selectInspector(.review)
            }

        case .highlightsApplied, .navigationCompleted, .bridgeDegraded, .bridgeFailed:
            break
        }
    }

    private func updateSelectionFromSummary(_ summary: PassageSelectionSummary, store: AppStore) {
        guard let docID = activeDocumentID,
              let docKey = activeDocumentKey,
              let revisionToken = activeRevisionToken,
              let document = state.document,
              document.documentID == docKey,
              let loaded = store.loadedDocument,
              loaded.id == docID,
              loaded.contentRevision == revisionToken.revision else {
            clearSelectionInState()
            return
        }

        let expectedSurface = DocumentReviewFormatting.expectedPassageSurface(
            presentationMode: store.presentationMode,
            format: loaded.format
        )
        let anchorSurface = expectedSurface.flatMap(DocumentReviewFormatting.anchorSurface(for:))
        let selection = buildSelectionContext(
            from: summary,
            store: store,
            docID: docID,
            docKey: docKey,
            loaded: loaded,
            revisionToken: revisionToken,
            availability: document.availability,
            expectedSurface: expectedSurface,
            anchorSurface: anchorSurface
        )

        if state.currentSelection != selection {
            publish { $0.currentSelection = selection }
        }
    }

    private func buildSelectionContext(
        from summary: PassageSelectionSummary,
        store: AppStore,
        docID: DocumentID,
        docKey: String,
        loaded: LoadedDocument,
        revisionToken: ReviewRevisionToken,
        availability: ReviewDocumentAvailability,
        expectedSurface: PassageSurfaceKind?,
        anchorSurface: AnchorSurfaceKind?
    ) -> ReviewSelectionContext? {
        guard availability.isAvailable,
              !loaded.isTruncatedExcerpt,
              let expectedSurface,
              let anchorSurface,
              summary.isActionable,
              let summarySurface = summary.surface,
              summarySurface == expectedSurface,
              !summary.previewText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              bridgeIdentityMatches(
                  surface: summarySurface,
                  documentURL: summary.documentURL,
                  contentRevision: summary.contentRevision,
                  loaded: loaded,
                  expectedSurface: expectedSurface
              ) else {
            return nil
        }

        // Reuse selectionID when summary coordinates have not changed to keep SwiftUI identity stable.
        let selectionID: String
        if let existing = trackedSelections.values.first(where: {
            $0.documentID == docID
                && $0.revision == revisionToken
                && $0.passageGeneration == summary.documentGeneration
                && $0.surface == summarySurface
                && $0.utf16Range == summary.utf16Range
                && $0.previewText == summary.previewText
        }) {
            selectionID = existing.selectionID
        } else {
            selectionID = UUID().uuidString
            recordTrackedSelection(
                TrackedSelection(
                    selectionID: selectionID,
                    documentID: docID,
                    documentKey: docKey,
                    revision: revisionToken,
                    passageGeneration: summary.documentGeneration,
                    surface: summarySurface,
                    utf16Range: summary.utf16Range,
                    previewText: summary.previewText
                )
            )
        }

        let sectionHeading: String?
        if summarySurface == .renderedMarkdown,
           let range = summary.utf16Range,
           let rendered = currentRenderedDocument(for: loaded, in: store) {
            sectionHeading = rendered.activeHeading(atCharacterOffset: range.location)?.outline.title
        } else {
            sectionHeading = nil
        }

        return ReviewSelectionContext(
            selectionID: selectionID,
            documentID: docKey,
            revision: revisionToken,
            quote: summary.previewText,
            sectionHeading: sectionHeading,
            locationLabel: sectionHeading == nil ? DocumentReviewFormatting.surfaceDisplayName(anchorSurface) : nil
        )
    }

    // MARK: - Baseline & Comparison Actions

    private func performCompareWithBaseline(baselineID: String?,
                                            documentKey: String,
                                            expectedRevision: ReviewRevisionToken) async {
        let session = sessionGeneration
        guard let store else { return }

        guard let revisionReviewStore = store.revisionReviewStore else {
            recordFailure(
                operationID: nil,
                documentKey: documentKey,
                scope: .version,
                message: "Revision comparison storage is unavailable."
            )
            return
        }

        switch await verifyAuthoritativeContext(
            expectedDocumentKey: documentKey,
            expectedRevision: expectedRevision,
            requireReviewAuthority: true
        ) {
        case .failure(let message):
            guard session == sessionGeneration else { return }
            recordFailure(operationID: nil, documentKey: documentKey, scope: .version, message: message)
            await refresh(forceLiveDiskVerification: true)

        case .success(let context):
            guard let reviewState = context.reviewState,
                  let authority = context.authority else {
                recordFailure(
                    operationID: nil,
                    documentKey: documentKey,
                    scope: .version,
                    message: "Review state is not yet available for this document."
                )
                return
            }

            guard !context.loaded.isTruncatedExcerpt else {
                recordFailure(
                    operationID: nil,
                    documentKey: documentKey,
                    scope: .version,
                    message: "You can’t compare versions in a partial preview."
                )
                return
            }

            let result = await revisionReviewStore.compareAgainstBaseline(
                for: reviewState,
                currentSourceText: context.loaded.sourceText
            )

            guard session == sessionGeneration,
                  activeDocumentID == context.documentID,
                  self.store?.loadedDocument?.contentRevision == context.liveRevision else {
                return
            }

            if let baselineID, result.baseline.map({ ReviewPresentationMapper.baselineID(for: $0.authority) }) != baselineID {
                recordFailure(operationID: nil, documentKey: documentKey, scope: .version,
                              message: "The review version is no longer available.")
                return
            }

            if let unavailable = result.unavailableReason {
                recordFailure(
                    operationID: nil,
                    documentKey: documentKey,
                    scope: .version,
                    message: DocumentReviewFormatting.unavailableComparisonMessage(for: unavailable)
                )
                return
            }

            guard let baseline = result.baseline,
                  let priorText = result.baselineText else {
                recordFailure(
                    operationID: nil,
                    documentKey: documentKey,
                    scope: .version,
                    message: "The saved text for the review version is unavailable."
                )
                return
            }

            let priorShort = DocumentReviewFormatting.shortRevision(baseline.authority.revision)
            let currentShort = DocumentReviewFormatting.shortRevision(authority.revision)
            let title = reviewState.title.isEmpty ? context.documentID.fileName : reviewState.title

            comparison = ReviewBaselineSheet(
                id: UUID(),
                title: title,
                relativePath: context.documentID.relativePath,
                format: context.loaded.format,
                priorText: priorText,
                currentText: result.currentText,
                priorRevisionID: baseline.authority.revision, currentRevisionID: authority.revision,
                priorLabel: "Review version (\(priorShort))",
                currentLabel: "Current version (\(currentShort))"
            )
            clearVersionFailureIfPresent(documentKey: documentKey)
        }
    }

    /// Only the pinned baseline is available today. Validate picker requests without changing it.
    private func performSelectBaseline(
        operationID: UUID,
        documentKey: String,
        baselineID: String
    ) async {
        let session = sessionGeneration
        guard let docID = activeDocumentID, let currentBaseline = state.document?.version.baseline,
              state.document?.documentID == documentKey else {
            failOperation(
                operationID,
                documentKey: documentKey,
                scope: .version,
                message: "Use the current version for future comparisons first."
            )
            return
        }

        let pinned = await store?.revisionReviewStore?.baseline(for: docID)
        guard session == sessionGeneration else { return }
        if currentBaseline.id == baselineID, let pinned,
           ReviewPresentationMapper.baselineID(for: pinned.authority) == baselineID {
            completeOperation(operationID)
        } else {
            failOperation(
                operationID,
                documentKey: documentKey,
                scope: .version,
                message: "The review version is no longer available."
            )
        }
    }

    private enum VersionAction: Equatable {
        case revision(HumanRevisionDecision)
        case read, review, reopen

        var description: String {
            switch self {
            case .revision(.advance): "change the comparison version"
            case .revision(.approve): "save revision approval"
            case .revision(.revoke): "revoke revision approval"
            case .read: "mark revision read"
            case .review: "mark Inbox item reviewed"
            case .reopen: "reopen Inbox review"
            }
        }
    }

    private func runVersionAction(
        _ action: VersionAction,
        operationID: UUID,
        documentKey: String,
        expectedRevision: ReviewRevisionToken
    ) async {
        let session = sessionGeneration
        func fail(_ message: String) {
            failOperation(operationID, documentKey: documentKey, scope: .version, message: message)
        }
        guard let store else {
            fail("Workspace is unavailable.")
            return
        }
        let verified = await verifyAuthoritativeContext(
            expectedDocumentKey: documentKey,
            expectedRevision: expectedRevision,
            requireReviewAuthority: true
        )
        guard !Task.isCancelled, session == sessionGeneration else { return }
        let context: VerifiedContext
        switch verified {
        case .failure(let message):
            fail(message)
            await refresh(forceLiveDiskVerification: true)
            return
        case .success(let value):
            context = value
        }
        guard let reviewState = context.reviewState, let authority = context.authority else {
            fail("Review authority is unavailable for this revision.")
            return
        }
        let source = context.loaded.isTruncatedExcerpt ? nil : context.loaded.sourceText
        do {
            let rejection: RevisionReviewRejection?
            switch action {
            case .revision(let decision):
                guard let revisions = store.revisionReviewStore else {
                    fail("Revision review storage is unavailable.")
                    return
                }
                rejection = try await revisions.apply(decision, to: context.loaded, state: reviewState, expected: authority)
            case .read, .review, .reopen:
                guard let inbox = store.reviewInboxStore else {
                    fail("Review store is unavailable.")
                    return
                }
                let result: ReviewActionResult
                if action == .read {
                    result = try await inbox.markRead(documentID: context.documentID, expectedRevision: context.liveRevision, sourceText: source)
                } else if action == .review {
                    result = try await inbox.markReviewed(documentID: context.documentID, expectedRevision: context.liveRevision)
                } else {
                    result = try await inbox.markUnreviewed(documentID: context.documentID, expectedRevision: context.liveRevision)
                }
                await handleInboxActionResult(result, operationID: operationID, documentID: context.documentID, documentKey: documentKey, expectedSession: session)
                if action != .read && session == sessionGeneration { store.recordInboxDecision(result) }
                return
            }
            if let rejection {
                guard session == sessionGeneration else { return }
                triggerRescanIfStale(rejection: rejection, libraryID: context.documentID.libraryID)
                fail(DocumentReviewFormatting.rejectionMessage(rejection))
            } else {
                await afterCommitBeforeSessionCheckForTesting?(operationID)
                guard session == sessionGeneration else {
                    reconcileCommittedOperationAcrossReset(operationID, for: context.documentID)
                    return
                }
                completeOperation(operationID)
            }
            await refresh()
        } catch {
            guard session == sessionGeneration else { return }
            fail("Could not \(action.description): \(error.localizedDescription)")
        }
    }

    private func handleInboxActionResult(
        _ result: ReviewActionResult,
        operationID: UUID,
        documentID: DocumentID,
        documentKey: String,
        expectedSession: UInt64
    ) async {
        switch result {
        case .applied:
            if let hook = afterCommitBeforeSessionCheckForTesting {
                await hook(operationID)
            }
            guard sessionGeneration == expectedSession else {
                reconcileCommittedOperationAcrossReset(operationID, for: documentID)
                if let store {
                    Task { @MainActor [weak store] in
                        await store?.refreshReviewInboxFromStore()
                    }
                }
                return
            }
            let previousRefresh = refreshGeneration
            await store?.refreshReviewInboxFromStore()
            guard sessionGeneration == expectedSession else {
                reconcileCommittedOperationAcrossReset(operationID, for: documentID)
                return
            }
            completeOperation(operationID)
            if refreshGeneration == previousRefresh { await refresh() }
        case .rejected(let rejection):
            guard sessionGeneration == expectedSession else { return }
            if case .staleRevision = rejection {
                scheduleLibraryRescan(libraryID: documentID.libraryID)
            }
            failOperation(
                operationID,
                documentKey: documentKey,
                scope: .version,
                message: DocumentReviewFormatting.inboxRejectionMessage(rejection)
            )
            await refresh()
        }
    }

    // MARK: - Annotation CRUD, Replies, Navigation & Reattachment

    private func performCreateAnnotation(_ request: ReviewCreateAnnotationRequest) async {
        let session = sessionGeneration
        guard let store else {
            failOperation(
                request.operationID,
                documentKey: request.documentID,
                scope: .composer,
                message: "Workspace is unavailable."
            )
            return
        }

        let trimmedBody = request.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if request.audience == .sharedComment && trimmedBody.isEmpty {
            failOperation(
                request.operationID,
                documentKey: request.documentID,
                scope: .composer,
                message: "Enter a message before sharing a comment with agents."
            )
            return
        }

        // Verify live disk bytes match the active loaded revision before capturing and persisting.
        let context: VerifiedContext
        switch await verifyAuthoritativeContext(
            expectedDocumentKey: request.documentID,
            expectedRevision: request.revision,
            requireReviewAuthority: false
        ) {
        case .failure(let message):
            guard session == sessionGeneration else { return }
            failOperation(
                request.operationID,
                documentKey: request.documentID,
                scope: .composer,
                message: message
            )
            await refresh(forceLiveDiskVerification: true)
            return
        case .success(let verified):
            context = verified
        }

        // Capture real selected quote and unambiguous anchor on demand from the active surface.
        let anchor: TextQuoteAnchor
        switch await captureVerifiedAnchor(
            selectionID: request.selectionID,
            original: request.originalAnchor,
            documentID: context.documentID,
            revision: request.revision,
            loaded: context.loaded,
            liveRevision: context.liveRevision,
            store: store
        ) {
        case .failure(let message):
            guard session == sessionGeneration else { return }
            failOperation(
                request.operationID,
                documentKey: request.documentID,
                scope: .composer,
                message: message
            )
            return
        case .success(let captured):
            anchor = captured
        }

        if let expected = request.expectedSelectionAnchor,
           expected != anchor || !expected.quote.utf16.elementsEqual(anchor.quote.utf16) {
            guard session == sessionGeneration else { return }
            failOperation(request.operationID, documentKey: request.documentID, scope: .composer,
                          message: "This passage changed. Select it again and check the complete quote before saving.")
            return
        }
        guard !Task.isCancelled, session == sessionGeneration else {
            return
        }
        guard activeDocumentID == context.documentID,
              self.store?.currentDocumentID == context.documentID,
              self.store?.loadedDocument?.id == context.documentID,
              self.store?.loadedDocument?.contentRevision == context.liveRevision else {
            failOperation(
                request.operationID,
                documentKey: request.documentID,
                scope: .composer,
                message: "This document updated to a newer revision before saving. Select the passage again and try again."
            )
            await refresh(forceLiveDiskVerification: true)
            return
        }
        pendingAnnotationWrites.insert(request.operationID)
        defer {
            pendingAnnotationWrites.remove(request.operationID)
            if inFlightOperationIDs.remove(request.operationID) != nil { publish() }
        }
        do {
            let createdTarget = try await store.annotations.create(
                in: context.documentID, audience: request.audience, anchor: anchor, body: trimmedBody
            )
            if let hook = afterCommitBeforeSessionCheckForTesting {
                await hook(request.operationID)
            }

            guard session == sessionGeneration else {
                reconcileCommittedOperationAcrossReset(request.operationID, for: context.documentID)
                return
            }

            // Pin baseline on first comment without overwriting any existing baseline.
            if let revisionReviewStore = store.revisionReviewStore,
               let reviewState = context.reviewState,
               let authority = context.authority {
                let sourceText: String? = context.loaded.isTruncatedExcerpt ? nil : context.loaded.sourceText
                let warning = await revisionWarning("Couldn’t save this version for comparison", action: {
                    try await revisionReviewStore.captureBaselineIfNeeded(
                        for: reviewState,
                        expected: authority,
                        sourceText: sourceText,
                        trigger: .commentCreated
                    ).rejection
                })
                if session == sessionGeneration { commentBaselineWarning = warning }
            }

            guard session == sessionGeneration else {
                reconcileCommittedOperationAcrossReset(request.operationID, for: context.documentID)
                return
            }
            selectedAnnotation = createdTarget
            completeOperation(request.operationID)
            await refresh()
            if session == sessionGeneration, request.audience == .privateNote, trimmedBody.isEmpty,
               cachedPrivateNotes.contains(where: { $0.id == createdTarget.id && $0.body.isEmpty }) {
                undoableHighlight = createdTarget
            }
        } catch {
            guard session == sessionGeneration else { return }
            failOperation(
                request.operationID,
                documentKey: request.documentID,
                scope: .composer,
                message: error.localizedDescription
            )
        }
    }

    private func performEditPrivateNote(_ request: ReviewEditPrivateNoteRequest) async {
        let session = sessionGeneration
        let scope = ReviewInspectorErrorScope.privateNote(request.noteID)

        guard let store,
              let docID = await verifyMutableDocument(documentKey: request.documentID, operationID: request.operationID, scope: scope) else {
            return
        }

        do {
            try await store.annotations.apply(.editPrivateNote(request.noteID, body: request.body), in: docID)
            if let hook = afterCommitBeforeSessionCheckForTesting {
                await hook(request.operationID)
            }
            guard session == sessionGeneration else {
                reconcileCommittedOperationAcrossReset(request.operationID, for: docID)
                return
            }
            completeOperation(request.operationID)
            await refresh()
        } catch {
            guard session == sessionGeneration else { return }
            failOperation(
                request.operationID,
                documentKey: request.documentID,
                scope: scope,
                message: error.localizedDescription
            )
        }
    }

    private func performReplyToThread(_ request: ReviewReplyRequest) async {
        let session = sessionGeneration
        let scope = ReviewInspectorErrorScope.sharedThread(request.threadID)

        let trimmed = request.body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            failOperation(
                request.operationID,
                documentKey: request.documentID,
                scope: scope,
                message: "Reply text cannot be empty."
            )
            return
        }

        guard let store,
              let docID = await verifyMutableDocument(documentKey: request.documentID, operationID: request.operationID, scope: scope) else {
            return
        }

        do {
            try await store.annotations.apply(.reply(request.threadID, body: trimmed), in: docID)
            if let hook = afterCommitBeforeSessionCheckForTesting {
                await hook(request.operationID)
            }
            guard session == sessionGeneration else {
                reconcileCommittedOperationAcrossReset(request.operationID, for: docID)
                return
            }
            completeOperation(request.operationID)
            await refresh()
        } catch {
            guard session == sessionGeneration else { return }
            failOperation(
                request.operationID,
                documentKey: request.documentID,
                scope: scope,
                message: error.localizedDescription
            )
        }
    }

    private func performSetThreadResolved(
        operationID: UUID,
        documentKey: String,
        threadID: UUID,
        isResolved: Bool
    ) async {
        let session = sessionGeneration
        let scope = ReviewInspectorErrorScope.sharedThread(threadID)

        guard let store,
              let docID = await verifyMutableDocument(documentKey: documentKey, operationID: operationID, scope: scope) else {
            return
        }

        do {
            try await store.annotations.apply(.setResolved(threadID, isResolved), in: docID)
            if let hook = afterCommitBeforeSessionCheckForTesting {
                await hook(operationID)
            }
            guard session == sessionGeneration else {
                reconcileCommittedOperationAcrossReset(operationID, for: docID)
                return
            }
            completeOperation(operationID)
            await refresh()
        } catch {
            guard session == sessionGeneration else { return }
            failOperation(
                operationID,
                documentKey: documentKey,
                scope: scope,
                message: error.localizedDescription
            )
        }
    }

    private func performNavigateToAnnotation(
        documentKey: String,
        target: ReviewAnnotationTarget
    ) async {
        let session = sessionGeneration
        guard let store,
              activeDocumentKey == documentKey,
              let loaded = store.loadedDocument,
              loaded.id == activeDocumentID else {
            return
        }

        selectedAnnotation = target
        publishSelectionHighlightUpdate(store: store, loaded: loaded)

        guard let resolved = resolvedAnchors[target] else {
            return
        }

        guard let range = resolved.navigableRange else {
            let detail = resolved.status.detailMessage
                ?? "Select a passage and reattach this annotation to navigate to it."
            recordFailure(
                operationID: nil,
                documentKey: documentKey,
                scope: scope(for: target),
                message: detail
            )
            return
        }

        let role: PassageHighlightRole = (target.kind == .privateNote) ? .privateNote : .sharedComment
        let navResult = await store.passageSelection.highlightAndJump(
            to: range,
            role: role,
            emphasize: true,
            clearAfterSeconds: 2.0
        )

        guard session == sessionGeneration, activeDocumentKey == documentKey else {
            return
        }

        if case .failure(let failure) = navResult {
            if case .staleDocumentGeneration = failure {
                return
            }
            recordFailure(
                operationID: nil,
                documentKey: documentKey,
                scope: scope(for: target),
                message: failure.userFacingMessage
            )
        }
    }

    private func performReattachAnnotation(_ request: ReviewReattachRequest) async {
        let session = sessionGeneration
        let targetScope = scope(for: request.target)

        guard let store else {
            failOperation(
                request.operationID,
                documentKey: request.documentID,
                scope: targetScope,
                message: "Workspace is unavailable."
            )
            return
        }

        let context: VerifiedContext
        switch await verifyAuthoritativeContext(
            expectedDocumentKey: request.documentID,
            expectedRevision: request.revision,
            requireReviewAuthority: false
        ) {
        case .failure(let message):
            guard session == sessionGeneration else { return }
            failOperation(
                request.operationID,
                documentKey: request.documentID,
                scope: targetScope,
                message: message
            )
            await refresh(forceLiveDiskVerification: true)
            return
        case .success(let verified):
            context = verified
        }

        let anchor: TextQuoteAnchor
        switch await captureVerifiedAnchor(
            selectionID: request.selectionID,
            documentID: context.documentID,
            revision: request.revision,
            loaded: context.loaded,
            liveRevision: context.liveRevision,
            store: store
        ) {
        case .failure(let message):
            guard session == sessionGeneration else { return }
            failOperation(
                request.operationID,
                documentKey: request.documentID,
                scope: targetScope,
                message: message
            )
            return
        case .success(let captured):
            anchor = captured
        }

        guard !Task.isCancelled, session == sessionGeneration else {
            return
        }
        guard activeDocumentID == context.documentID,
              self.store?.currentDocumentID == context.documentID,
              self.store?.loadedDocument?.id == context.documentID,
              self.store?.loadedDocument?.contentRevision == context.liveRevision else {
            failOperation(
                request.operationID,
                documentKey: request.documentID,
                scope: targetScope,
                message: "This document updated to a newer revision before reattaching. Select the passage again and try again."
            )
            await refresh(forceLiveDiskVerification: true)
            return
        }

        do {
            try await store.annotations.apply(.reattach(request.target, anchor), in: context.documentID)
            if let hook = afterCommitBeforeSessionCheckForTesting {
                await hook(request.operationID)
            }
            guard session == sessionGeneration else {
                reconcileCommittedOperationAcrossReset(request.operationID, for: context.documentID)
                return
            }
            selectedAnnotation = request.target
            completeOperation(request.operationID)
            await refresh()
        } catch {
            guard session == sessionGeneration else { return }
            failOperation(
                request.operationID,
                documentKey: request.documentID,
                scope: targetScope,
                message: error.localizedDescription
            )
        }
    }

    private func performDeleteAnnotation(
        operationID: UUID,
        documentKey: String,
        target: ReviewAnnotationTarget
    ) async {
        let session = sessionGeneration
        let targetScope = scope(for: target)

        guard let store,
              let docID = await verifyMutableDocument(documentKey: documentKey, operationID: operationID, scope: targetScope) else {
            return
        }

        do {
            try await store.annotations.apply(.delete(target), in: docID)
            if let hook = afterCommitBeforeSessionCheckForTesting {
                await hook(operationID)
            }
            guard session == sessionGeneration else {
                reconcileCommittedOperationAcrossReset(operationID, for: docID)
                return
            }
            if selectedAnnotation == target {
                selectedAnnotation = nil
            }
            completeOperation(operationID)
            await refresh()
        } catch {
            guard session == sessionGeneration else { return }
            failOperation(
                operationID,
                documentKey: documentKey,
                scope: targetScope,
                message: error.localizedDescription
            )
        }
    }

    // MARK: - Live Disk & Authority Verification

    private func verifyAuthoritativeContext(
        expectedDocumentKey: String,
        expectedRevision: ReviewRevisionToken,
        requireReviewAuthority: Bool
    ) async -> VerificationOutcome<VerifiedContext> {
        let session = sessionGeneration
        guard let store,
              let docID = activeDocumentID,
              activeDocumentKey == expectedDocumentKey,
              store.currentDocumentID == docID,
              let loaded = store.loadedDocument,
              loaded.id == docID else {
            return .failure("The active document changed before this action could run.")
        }

        guard loaded.contentRevision == expectedRevision.revision else {
            return .failure("This document updated to a newer revision. Review the latest version and try again.")
        }

        guard let library = store.library(for: docID.libraryID) else {
            return .failure("This document’s library is no longer registered.")
        }
        guard !store.offlineLibraryIDs.contains(docID.libraryID) else {
            return .failure("Library “\(library.displayName)” is currently offline.")
        }

        let diskResult = await diskVerifier(docID, library, loaded.contentRevision)

        guard session == sessionGeneration,
              let store = self.store,
              store.currentDocumentID == docID,
              store.loadedDocument?.contentRevision == loaded.contentRevision else {
            return .failure("The active document changed while verifying the file on disk.")
        }

        let liveRevision: String
        switch diskResult {
        case .matches(let revision):
            lastVerifiedDiskRevision = VerifiedDiskRevision(documentID: docID, revision: revision, generation: expectedRevision.revisionGeneration)
            liveRevision = revision
        case .staleOnDisk(let liveDiskRev):
            lastVerifiedDiskRevision = nil
            scheduleLibraryRescan(libraryID: docID.libraryID)
            return .failure(
                "This file changed on disk (now \(DocumentReviewFormatting.shortRevision(liveDiskRev))). Wait for reload before applying review actions."
            )
        case .unavailable(let reason):
            lastVerifiedDiskRevision = nil
            return .failure(reason)
        }

        let reviewState: ReviewDocumentState?
        if let reviewInboxStore = store.reviewInboxStore {
            reviewState = await reviewInboxStore.documentState(for: docID)
        } else {
            reviewState = nil
        }

        guard session == sessionGeneration,
              let store = self.store,
              store.currentDocumentID == docID,
              store.loadedDocument?.contentRevision == liveRevision else {
            return .failure("The active document changed before this action completed.")
        }

        if let reviewState, reviewState.presence != .present {
            return .failure(DocumentReviewFormatting.presenceMessage(reviewState.presence))
        }

        var authority: DocumentRevisionAuthority?
        if let reviewState,
           reviewState.presence == .present,
           reviewState.currentRevision == liveRevision,
           reviewState.revisionGeneration == expectedRevision.revisionGeneration {
            authority = DocumentRevisionAuthority(reviewState: reviewState)
        }

        if requireReviewAuthority {
            guard store.reviewInboxStore != nil else {
                return .failure("The durable review store is unavailable.")
            }
            guard let reviewState else {
                scheduleLibraryRescan(libraryID: docID.libraryID)
                return .failure("Waiting for the review store to index this document’s revision.")
            }
            guard reviewState.presence == .present else {
                return .failure(DocumentReviewFormatting.presenceMessage(reviewState.presence))
            }
            guard reviewState.currentRevision == liveRevision else {
                scheduleLibraryRescan(libraryID: docID.libraryID)
                return .failure("The review store has not finished syncing the latest revision on disk yet.")
            }
            guard reviewState.revisionGeneration == expectedRevision.revisionGeneration else {
                return .failure("This revision is outdated (now gen \(reviewState.revisionGeneration)). Review the current version and try again.")
            }
            authority = DocumentRevisionAuthority(reviewState: reviewState)
        }

        return .success(
            VerifiedContext(
                documentID: docID,
                documentKey: expectedDocumentKey,
                loaded: loaded,
                library: library,
                liveRevision: liveRevision,
                reviewState: reviewState,
                authority: authority
            )
        )
    }

    private func verifyMutableDocument(
        documentKey: String,
        operationID: UUID,
        scope: ReviewInspectorErrorScope
    ) async -> DocumentID? {
        guard let store,
              let docID = activeDocumentID,
              activeDocumentKey == documentKey,
              store.currentDocumentID == docID,
              let document = state.document,
              document.documentID == documentKey else {
            failOperation(
                operationID,
                documentKey: documentKey,
                scope: scope,
                message: "The active document changed before this action could run."
            )
            return nil
        }

        guard document.availability.isAvailable else {
            failOperation(
                operationID,
                documentKey: documentKey,
                scope: scope,
                message: document.availability.bannerMessage ?? "This document is currently unavailable."
            )
            return nil
        }

        let session = sessionGeneration
        let verification = await verifyAuthoritativeContext(
            expectedDocumentKey: documentKey,
            expectedRevision: document.version.currentRevision,
            requireReviewAuthority: false
        )
        guard session == sessionGeneration, !Task.isCancelled else { return nil }
        switch verification {
        case .success(let context):
            return context.documentID
        case .failure(let message):
            failOperation(operationID, documentKey: documentKey, scope: scope, message: message)
            await refresh(forceLiveDiskVerification: true)
            return nil
        }
    }

    // MARK: - On-Demand Selection Snapshot & Anchor Capture

    /// A draft captures its exact anchor once, on explicit composition. Selection
    /// tracking stays cheap, including on HTML. This snapshot never writes a note.
    func draftAnchor(for selection: ReviewSelectionContext) async -> TextQuoteAnchor? {
        guard let store, let docID = activeDocumentID, selection.documentID == activeDocumentKey,
              let loaded = store.loadedDocument, loaded.id == docID,
              selection.revision == activeRevisionToken else { return nil }
        let session = sessionGeneration
        let result = await captureVerifiedAnchor(selectionID: selection.selectionID, documentID: docID,
                                                 revision: selection.revision, loaded: loaded,
                                                 liveRevision: loaded.contentRevision, store: store)
        guard session == sessionGeneration, case .success(let anchor) = result else { return nil }
        return anchor
    }

    func markDraftQuote(_ anchor: TextQuoteAnchor?) {
        draftAnchor = anchor
        guard let store, let loaded = store.loadedDocument else { return }
        let surface = DocumentReviewFormatting.expectedPassageSurface(presentationMode: store.presentationMode, format: loaded.format)
        syncHighlightsIfReady(store: store, loaded: loaded, expectedSurface: surface)
    }

    private func captureVerifiedAnchor(
        selectionID: String,
        original: TextQuoteAnchor? = nil,
        documentID: DocumentID,
        revision: ReviewRevisionToken,
        loaded: LoadedDocument,
        liveRevision: String,
        store: AppStore
    ) async -> VerificationOutcome<TextQuoteAnchor> {
        guard !loaded.isTruncatedExcerpt else {
            return .failure("Annotations are unavailable for truncated preview excerpts.")
        }

        if let original {
            guard revision == activeRevisionToken,
                  original.anchoredRevision == liveRevision, loaded.id == documentID,
                  let expected = DocumentReviewFormatting.expectedPassageSurface(presentationMode: store.presentationMode, format: loaded.format),
                  DocumentReviewFormatting.anchorSurface(for: expected) == original.surface,
                  case .success(let snapshot) = await store.passageSelection.captureVisibleDocumentText(),
                  bridgeIdentityMatches(surface: snapshot.surface, documentURL: snapshot.documentURL,
                                        contentRevision: snapshot.contentRevision, loaded: loaded, expectedSurface: expected)
            else { return .failure("The original quote is unavailable here. Select the passage again.") }
            let exact = await Task.detached(priority: .userInitiated) {
                DocumentReviewAnchorEngine.verifiesOriginalQuote(original, in: snapshot.visibleText, revision: liveRevision)
            }.value
            guard exact, store.passageSelection.documentGeneration == snapshot.documentGeneration,
                  revision == activeRevisionToken else {
                return .failure("The original quote changed or occurs more than once. Select the exact passage again.")
            }
            return .success(original)
        }

        guard let tracked = trackedSelections[selectionID],
              tracked.documentID == documentID,
              tracked.revision == revision else {
            return .failure("Your selection is no longer current. Select a passage in this revision and try again.")
        }

        guard let expectedSurface = DocumentReviewFormatting.expectedPassageSurface(
                  presentationMode: store.presentationMode,
                  format: loaded.format
              ),
              let anchorSurface = DocumentReviewFormatting.anchorSurface(for: expectedSurface),
              tracked.surface == expectedSurface else {
            return .failure("The reader surface changed. Select a passage in the current view and try again.")
        }

        guard store.passageSelection.documentGeneration == tracked.passageGeneration else {
            return .failure("The document reloaded after you selected text. Select the passage again.")
        }

        let snapshotResult = await store.passageSelection.capturePassageSnapshot()
        let snapshot: PassageDocumentSnapshot
        switch snapshotResult {
        case .success(let value):
            snapshot = value
        case .failure(let failure):
            return .failure(failure.userFacingMessage)
        }

        guard snapshot.documentGeneration == tracked.passageGeneration,
              snapshot.surface == expectedSurface,
              bridgeIdentityMatches(
                  surface: snapshot.surface,
                  documentURL: snapshot.documentURL,
                  contentRevision: snapshot.contentRevision,
                  loaded: loaded,
                  expectedSurface: expectedSurface
              ) else {
            return .failure("The reader surface changed while capturing the selected passage. Please select again.")
        }

        guard snapshot.hasSelection,
              let selectionRange = snapshot.selectionRange,
              let selectedText = snapshot.selectedText,
              !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure("No visible text is currently selected. Select a passage and try again.")
        }

        if let expectedRange = tracked.utf16Range {
            guard selectionRange == expectedRange else {
                return .failure("The selection changed before saving. Confirm your selection and try again.")
            }
        } else if !selectionPreviewMatches(trackedPreview: tracked.previewText, capturedSelectedText: selectedText) {
            return .failure("The selected passage changed before saving. Confirm your selection and try again.")
        }

        let captureOutcome = await Task.detached(priority: .userInitiated) {
            DocumentReviewAnchorEngine.captureUnambiguousAnchor(
                in: snapshot.visibleText,
                range: selectionRange,
                surface: anchorSurface,
                revision: liveRevision
            )
        }.value

        switch captureOutcome {
        case .captured(let anchor):
            return .success(anchor)
        case .rejected(let message):
            return .failure(message)
        }
    }

    // MARK: - Visible Text & Highlight Synchronization

    private enum ActiveSurfaceText {
        case ready(
            surface: AnchorSurfaceKind,
            visibleText: String,
            fallbackSurface: AnchorSurfaceKind?,
            fallbackText: String?,
            headings: [HeadingAnchorSpan]
        )
        case pendingSurface
        case unavailable(detail: String)
    }

    private func resolveVisibleTextForActiveSurface(
        store: AppStore,
        loaded: LoadedDocument,
        expectedSurface: PassageSurfaceKind?,
        anchorSurface: AnchorSurfaceKind?
    ) async -> ActiveSurfaceText {
        guard let expectedSurface else {
            return .pendingSurface
        }

        switch expectedSurface {
        case .renderedMarkdown:
            if let rendered = currentRenderedDocument(for: loaded, in: store) {
                let headings = rendered.headings.map {
                    HeadingAnchorSpan(location: $0.range.location, title: $0.outline.title)
                }
                return .ready(
                    surface: .renderedMarkdown,
                    visibleText: rendered.attributedString.string,
                    fallbackSurface: loaded.isTruncatedExcerpt ? nil : .markdownSource,
                    fallbackText: loaded.isTruncatedExcerpt ? nil : loaded.sourceText,
                    headings: headings
                )
            }
            if store.isRenderingDocument || isRenderedDocumentStale(for: loaded, in: store) {
                return .pendingSurface
            }
            return .unavailable(detail: "Rendered view is unavailable for this document.")

        case .markdownSource:
            guard !loaded.isTruncatedExcerpt else {
                return .unavailable(detail: "Passage anchoring is unavailable for truncated preview excerpts.")
            }
            let rendered = currentRenderedDocument(for: loaded, in: store)
            let renderedFallback = rendered?.attributedString.string
            return .ready(
                surface: .markdownSource,
                visibleText: loaded.sourceText,
                fallbackSurface: renderedFallback != nil ? .renderedMarkdown : nil,
                fallbackText: renderedFallback,
                headings: []
            )

        case .isolatedHTML:
            guard let anchorSurface else {
                return .unavailable(detail: "HTML visible text surface is unavailable.")
            }
            let bridge = store.passageSelection
            if case .failed(let failure) = bridge.status {
                return .unavailable(detail: failure.userFacingMessage)
            }
            guard bridge.isReady,
                  bridge.activeSurface == .isolatedHTML,
                  bridgeIdentityMatches(
                      surface: .isolatedHTML,
                      documentURL: bridge.activeDocumentIdentity?.documentURL,
                      contentRevision: bridge.activeDocumentIdentity?.contentRevision,
                      loaded: loaded,
                      expectedSurface: .isolatedHTML
                  ) else {
                return .pendingSurface
            }

            let captured = await bridge.captureVisibleDocumentText()
            switch captured {
            case .success(let snap):
                guard bridgeIdentityMatches(
                    surface: snap.surface,
                    documentURL: snap.documentURL,
                    contentRevision: snap.contentRevision,
                    loaded: loaded,
                    expectedSurface: .isolatedHTML
                ) else {
                    return .pendingSurface
                }
                return .ready(
                    surface: anchorSurface,
                    visibleText: snap.visibleText,
                    fallbackSurface: nil,
                    fallbackText: nil,
                    headings: []
                )
            case .failure(.surfaceNotReady), .failure(.noActiveSurface), .failure(.staleDocumentGeneration):
                return .pendingSurface
            case .failure(let failure):
                return .unavailable(detail: failure.userFacingMessage)
            }

        case .htmlSource:
            return .unavailable(detail: "Switch to HTML Preview to view and navigate anchored passages.")
        }
    }

    private func buildHighlights(for loaded: LoadedDocument, surface: PassageSurfaceKind) -> [PassageHighlight] {
        var highlights: [PassageHighlight] = []
        highlights.reserveCapacity(cachedPrivateNotes.count + cachedSharedThreads.count)
        if let anchor = draftAnchor, anchor.anchoredRevision == loaded.contentRevision,
           DocumentReviewFormatting.anchorSurface(for: surface) == anchor.surface {
            highlights.append(PassageHighlight(id: "draft-original", utf16Range: anchor.utf16Range, role: .activeSelection, isEmphasized: true))
        }

        for note in cachedPrivateNotes {
            let target = ReviewAnnotationTarget(id: note.id, kind: .privateNote)
            guard let resolved = resolvedAnchors[target] else { continue }
            switch resolved.resolution {
            case .attached(let range):
                highlights.append(
                    PassageHighlight(
                        id: "private:\(note.id.uuidString)",
                        utf16Range: range,
                        role: .privateNote,
                        isEmphasized: selectedAnnotation == target
                    )
                )
            case .ambiguous(let ranges) where selectedAnnotation == target:
                for (index, range) in ranges.prefix(Self.maxAmbiguousCandidateHighlights).enumerated() {
                    highlights.append(
                        PassageHighlight(
                            id: "private-ambig:\(note.id.uuidString):\(index)",
                            utf16Range: range,
                            role: .reattachCandidate,
                            isEmphasized: false
                        )
                    )
                }
            case .ambiguous, .missing:
                break
            }
        }

        for thread in cachedSharedThreads {
            let target = ReviewAnnotationTarget(id: thread.id, kind: .sharedComment)
            guard let resolved = resolvedAnchors[target] else { continue }
            let isSelected = (selectedAnnotation == target)
            switch resolved.resolution {
            case .attached(let range):
                // Highlight all open shared threads, plus a resolved thread when explicitly selected.
                if !thread.isResolved || isSelected {
                    highlights.append(
                        PassageHighlight(
                            id: "shared:\(thread.id.uuidString)",
                            utf16Range: range,
                            role: .sharedComment,
                            isEmphasized: isSelected
                        )
                    )
                }
            case .ambiguous(let ranges) where isSelected:
                for (index, range) in ranges.prefix(Self.maxAmbiguousCandidateHighlights).enumerated() {
                    highlights.append(
                        PassageHighlight(
                            id: "shared-ambig:\(thread.id.uuidString):\(index)",
                            utf16Range: range,
                            role: .reattachCandidate,
                            isEmphasized: false
                        )
                    )
                }
            case .ambiguous, .missing:
                break
            }
        }

        return highlights
    }

    private func invalidateHighlightSync() {
        highlightGeneration &+= 1
        highlightSyncTask?.cancel()
        highlightSyncTask = nil
    }

    private func syncHighlightsIfReady(
        store: AppStore,
        loaded: LoadedDocument,
        expectedSurface: PassageSurfaceKind?
    ) {
        guard let expectedSurface,
              DocumentReviewFormatting.anchorSurface(for: expectedSurface) != nil else {
            return
        }

        let bridge = store.passageSelection
        guard bridge.isReady,
              bridge.activeSurface == expectedSurface,
              bridgeIdentityMatches(
                  surface: expectedSurface,
                  documentURL: bridge.activeDocumentIdentity?.documentURL,
                  contentRevision: bridge.activeDocumentIdentity?.contentRevision,
                  loaded: loaded,
                  expectedSurface: expectedSurface
              ) else {
            return
        }

        let passageGeneration = bridge.documentGeneration
        let highlights = buildHighlights(for: loaded, surface: expectedSurface)
        invalidateHighlightSync()
        if highlights.isEmpty && bridge.persistentHighlights.isEmpty {
            lastAppliedHighlights = []
            lastAppliedHighlightPassageGeneration = passageGeneration
            return
        }
        if highlights == lastAppliedHighlights && bridge.persistentHighlights == highlights && lastAppliedHighlightPassageGeneration == passageGeneration {
            return
        }

        let expectedHighlightGen = highlightGeneration
        let expectedSession = sessionGeneration
        highlightSyncTask = Task { @MainActor [weak self] in
            guard let self, let store = self.store else { return }
            defer {
                if self.highlightGeneration == expectedHighlightGen {
                    self.highlightSyncTask = nil
                }
            }
            guard !Task.isCancelled, self.highlightGeneration == expectedHighlightGen,
                  store.currentDocumentID == loaded.id, store.loadedDocument?.contentRevision == loaded.contentRevision,
                  store.passageSelection.documentGeneration == passageGeneration else { return }
            let result = await store.passageSelection.setHighlights(highlights)
            guard !Task.isCancelled,
                  self.sessionGeneration == expectedSession,
                  self.highlightGeneration == expectedHighlightGen else {
                return
            }
            if case .success(let applied) = result {
                self.lastAppliedHighlights = highlights
                self.lastAppliedHighlightPassageGeneration = applied.documentGeneration
            }
        }
    }

    private func publishSelectionHighlightUpdate(store: AppStore, loaded: LoadedDocument) {
        publish()
        let expectedSurface = DocumentReviewFormatting.expectedPassageSurface(
            presentationMode: store.presentationMode,
            format: loaded.format
        )
        syncHighlightsIfReady(store: store, loaded: loaded, expectedSurface: expectedSurface)
    }

    // MARK: - Helpers

    private func isReviewInspectorVisible(store: AppStore) -> Bool {
        store.showOutline && !store.isDistractionFree && store.selectedInspectorTab == .review
    }

    private func shouldPinBaselineOnReviewStart(
        store: AppStore,
        reviewState: ReviewDocumentState
    ) -> Bool {
        if isReviewInspectorVisible(store: store) {
            return true
        }
        return reviewState.isPendingInInbox
    }

    private func isRenderedDocumentStale(
        for loaded: LoadedDocument,
        in store: AppStore
    ) -> Bool {
        guard store.renderedDocument != nil else {
            return false
        }
        return store.currentRenderedDocument(for: loaded) == nil
    }

    private func currentRenderedDocument(
        for loaded: LoadedDocument,
        in store: AppStore
    ) -> RenderedMarkdownDocument? {
        store.currentRenderedDocument(for: loaded)
    }

    private func isRefreshCurrent(
        session: UInt64,
        refresh: UInt64,
        documentID: DocumentID,
        loadedRevision: String
    ) -> Bool {
        guard !Task.isCancelled,
              sessionGeneration == session,
              refreshGeneration == refresh,
              let store,
              store.currentDocumentID == documentID,
              store.loadedDocument?.id == documentID,
              store.loadedDocument?.contentRevision == loadedRevision else {
            return false
        }
        return true
    }

    private func bridgeIdentityMatches(
        surface: PassageSurfaceKind,
        documentURL: URL?,
        contentRevision: String?,
        loaded: LoadedDocument,
        expectedSurface: PassageSurfaceKind
    ) -> Bool {
        guard surface == expectedSurface else {
            return false
        }
        if expectedSurface == .renderedMarkdown,
           let store,
           store.currentRenderedDocument(for: loaded) == nil {
            return false
        }
        if let documentURL,
           documentURL.standardizedFileURL != loaded.fileURL.standardizedFileURL {
            return false
        }
        if let contentRevision {
            return contentRevision == loaded.contentRevision
        }
        // Require at least one matching identifier (URL or revision) so an unbound surface cannot match.
        return documentURL?.standardizedFileURL == loaded.fileURL.standardizedFileURL
    }

    private func launchOperation(
        _ operationID: UUID,
        body: @escaping @MainActor () async -> Void
    ) {
        guard !inFlightOperationIDs.contains(operationID) else { return }
        inFlightOperationIDs.insert(operationID)
        publish()

        let session = sessionGeneration
        let taskKey = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if let self {
                    self.actionTasks.removeValue(forKey: taskKey)
                    if self.sessionGeneration == session, self.inFlightOperationIDs.remove(operationID) != nil {
                        self.publish()
                    }
                }
            }
            guard let self, !Task.isCancelled, self.sessionGeneration == session else { return }
            await body()
        }
        actionTasks[taskKey] = task
    }

    private func launchUnkeyedAction(
        body: @escaping @MainActor () async -> Void
    ) {
        let session = sessionGeneration
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                self?.actionTasks.removeValue(forKey: taskID)
            }
            guard let self, !Task.isCancelled, self.sessionGeneration == session else { return }
            await body()
        }
        actionTasks[taskID] = task
    }

    private func scheduleCoalescedRefresh(
        debounce: Duration? = nil
    ) {
        activeRefreshTaskID &+= 1
        let taskID = activeRefreshTaskID
        activeRefreshTask?.cancel()
        activeRefreshTask = Task { @MainActor [weak self] in
            defer {
                if self?.activeRefreshTaskID == taskID {
                    self?.activeRefreshTask = nil
                }
            }
            if let debounce, debounce > .zero {
                do {
                    try await Task.sleep(for: debounce)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            await self?.performRefresh()
        }
    }

    private func reconcileCommittedOperationAcrossReset(
        _ operationID: UUID,
        for documentID: DocumentID
    ) {
        completeOperation(operationID)
        if store?.currentDocumentID == documentID {
            scheduleCoalescedRefresh()
        }
    }

    private func completeOperation(_ operationID: UUID) {
        inFlightOperationIDs.remove(operationID)
        if completedOperationIDs.insert(operationID).inserted {
            completedOperationOrder.append(operationID)
            if completedOperationOrder.count > Self.maxCompletedOperationHistory {
                let evicted = completedOperationOrder.removeFirst()
                completedOperationIDs.remove(evicted)
            }
        }
        if activeFailure?.operationID == operationID {
            activeFailure = nil
        }
        publish()
    }

    private func failOperation(
        _ operationID: UUID,
        documentKey: String,
        scope: ReviewInspectorErrorScope,
        message: String
    ) {
        inFlightOperationIDs.remove(operationID)
        activeFailure = ReviewInspectorFailure(
            operationID: operationID,
            documentID: documentKey,
            scope: scope,
            message: message
        )
        publish()
    }

    private func recordFailure(
        operationID: UUID?,
        documentKey: String,
        scope: ReviewInspectorErrorScope,
        message: String
    ) {
        activeFailure = ReviewInspectorFailure(
            operationID: operationID,
            documentID: documentKey,
            scope: scope,
            message: message
        )
        publish()
    }

    private func clearVersionFailureIfPresent(documentKey: String) {
        if let failure = activeFailure,
           failure.scope == .version,
           failure.documentID == nil || failure.documentID == documentKey {
            activeFailure = nil
            publish()
        }
    }

    private func makeOperationState() -> ReviewInspectorOperationState {
        ReviewInspectorOperationState(
            inFlightOperationIDs: inFlightOperationIDs,
            completedOperationIDs: completedOperationIDs,
            failure: activeFailure
        )
    }

    private func publish(_ update: (inout ReviewInspectorState) -> Void = { _ in }) {
        var next = state
        update(&next)
        next.selectedAnnotation = selectedAnnotation
        next.operations = makeOperationState()
        state = next
    }

    private func clearSelectionInState() {
        guard state.currentSelection != nil else { return }
        publish { $0.currentSelection = nil }
    }

    private func recordTrackedSelection(_ selection: TrackedSelection) {
        trackedSelections[selection.selectionID] = selection
        trackedSelectionOrder.append(selection.selectionID)
        while trackedSelectionOrder.count > Self.maxTrackedSelections {
            let evicted = trackedSelectionOrder.removeFirst()
            trackedSelections.removeValue(forKey: evicted)
        }
    }

    private func clearTrackedSelections() {
        trackedSelections.removeAll()
        trackedSelectionOrder.removeAll()
    }

    private func pruneTrackedSelections(olderThanOrEqualTo generation: UInt64) {
        trackedSelections = trackedSelections.filter { $0.value.passageGeneration > generation }
        trackedSelectionOrder.removeAll { trackedSelections[$0] == nil }
    }

    private func scope(for target: ReviewAnnotationTarget) -> ReviewInspectorErrorScope {
        switch target.kind {
        case .privateNote:
            return .privateNote(target.id)
        case .sharedComment:
            return .sharedThread(target.id)
        }
    }

    private func triggerRescanIfStale(rejection: RevisionReviewRejection, libraryID: UUID) {
        switch rejection {
        case .staleRevision, .staleAuthority:
            scheduleLibraryRescan(libraryID: libraryID)
        case .invalidRevision, .documentMismatch, .documentUnavailable:
            break
        }
    }

    private func scheduleLibraryRescan(libraryID: UUID) {
        guard let store, store.library(for: libraryID) != nil else { return }
        let monitor = store.changeMonitor
        Task {
            if await monitor.isMonitoring(libraryID: libraryID) {
                _ = await monitor.rescan(libraryID: libraryID, forceFullHash: false)
            }
        }
    }

    private func cancelTasks(includeActiveRefreshTask: Bool) {
        if includeActiveRefreshTask {
            activeRefreshTaskID &+= 1
            activeRefreshTask?.cancel()
            activeRefreshTask = nil
        }
        highlightSyncTask?.cancel()
        highlightSyncTask = nil
        for task in actionTasks.values {
            task.cancel()
        }
    }

    private func selectionPreviewMatches(
        trackedPreview: String,
        capturedSelectedText: String
    ) -> Bool {
        let normalizedTracked = Self.collapseWhitespace(trackedPreview)
        let normalizedCaptured = Self.collapseWhitespace(capturedSelectedText)
        guard !normalizedTracked.isEmpty, !normalizedCaptured.isEmpty else {
            return false
        }
        if normalizedCaptured == normalizedTracked || normalizedCaptured.hasPrefix(normalizedTracked) {
            return true
        }
        // When JS `slice(0, 240)` trimmed a trailing surrogate or whitespace differently from DOM visible text,
        // verify the shared normalized prefix matches closely.
        let trackedNS = trackedPreview as NSString
        if trackedNS.length >= PassageSelectionSummary.maxPreviewUTF16Length - 2 {
            let safePrefixLength = max(1, min(normalizedTracked.count - 1, normalizedCaptured.count))
            return normalizedCaptured.prefix(safePrefixLength) == normalizedTracked.prefix(safePrefixLength)
        }
        return false
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

@MainActor
private extension AppStore {
    var annotations: WorkspaceAnnotations {
        WorkspaceAnnotations(notes: privateNoteStore, comments: sharedCommentStore)
    }
}
