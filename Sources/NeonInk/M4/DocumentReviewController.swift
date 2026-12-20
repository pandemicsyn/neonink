import Foundation
import NeonInkCore
import Observation

// MARK: - Review Baseline Comparison Sheet Model

/// Standalone comparison payload for presenting a document's pinned review baseline against
/// its current revision, strictly independent of M2's last-read comparison state.
public struct ReviewBaselineSheet: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let title: String
    public let relativePath: String
    public let format: DocumentFormat
    public let priorText: String
    public let currentText: String
    public let priorLabel: String
    public let currentLabel: String

    public init(
        id: UUID = UUID(),
        title: String,
        relativePath: String,
        format: DocumentFormat,
        priorText: String,
        currentText: String,
        priorLabel: String,
        currentLabel: String
    ) {
        self.id = id
        self.title = title
        self.relativePath = relativePath
        self.format = format
        self.priorText = priorText
        self.currentText = currentText
        self.priorLabel = priorLabel
        self.currentLabel = currentLabel
    }
}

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
    @ObservationIgnored private var awaitingRenderedMarkdownRefresh = false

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
    @ObservationIgnored private var resolvedAnchors: [ReviewAnnotationTarget: ResolvedAnnotationAnchor] = [:]
    @ObservationIgnored private var cachedPrivateNotes: [PrivateNote] = []
    @ObservationIgnored private var cachedSharedThreads: [SharedCommentThread] = []
    @ObservationIgnored private var lastAppliedHighlights: [PassageHighlight] = []
    @ObservationIgnored private var lastAppliedHighlightPassageGeneration: UInt64?

    @ObservationIgnored private var inFlightOperationIDs: Set<UUID> = []
    @ObservationIgnored private var completedOperationOrder: [UUID] = []
    @ObservationIgnored private var completedOperationIDs: Set<UUID> = []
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
    }

    private enum RefreshMode {
        case explicit
        case coalescedSurfaceReady
        case coalescedRenderReady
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
        cancelAllTasks()
    }

    // MARK: - Public Fixed Contract

    public func send(_ action: ReviewInspectorAction) {
        switch action {
        case .dismissError(let failureID):
            if activeFailure?.id == failureID {
                activeFailure = nil
                publishUpdatedOperationState()
            }

        case .compareWithBaseline(let documentID, _, let currentRevision):
            launchUnkeyedAction { [weak self] in
                await self?.performCompareWithBaseline(
                    documentKey: documentID,
                    expectedRevision: currentRevision
                )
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
                await self?.performAdvanceBaseline(
                    operationID: operationID,
                    documentKey: documentID,
                    expectedRevision: revision
                )
            }

        case .approveCurrentRevision(let operationID, let documentID, let revision):
            launchOperation(operationID) { [weak self] in
                await self?.performApproveCurrentRevision(
                    operationID: operationID,
                    documentKey: documentID,
                    expectedRevision: revision
                )
            }

        case .revokeApproval(let operationID, let documentID, let revision):
            launchOperation(operationID) { [weak self] in
                await self?.performRevokeApproval(
                    operationID: operationID,
                    documentKey: documentID,
                    expectedRevision: revision
                )
            }

        case .markRevisionRead(let operationID, let documentID, let revision):
            launchOperation(operationID) { [weak self] in
                await self?.performMarkRevisionRead(
                    operationID: operationID,
                    documentKey: documentID,
                    expectedRevision: revision
                )
            }

        case .markInboxReviewed(let operationID, let documentID, let revision):
            launchOperation(operationID) { [weak self] in
                await self?.performMarkInboxReviewed(
                    operationID: operationID,
                    documentKey: documentID,
                    expectedRevision: revision
                )
            }

        case .reopenInboxReview(let operationID, let documentID, let revision):
            launchOperation(operationID) { [weak self] in
                await self?.performReopenInboxReview(
                    operationID: operationID,
                    documentKey: documentID,
                    expectedRevision: revision
                )
            }

        case .createAnnotation(let request):
            launchOperation(request.operationID) { [weak self] in
                await self?.performCreateAnnotation(request)
            }

        case .editPrivateNote(let request):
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
            launchOperation(request.operationID) { [weak self] in
                await self?.performReattachAnnotation(request)
            }

        case .deleteAnnotation(let operationID, let documentID, let target):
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

    private func refresh(forceLiveDiskVerification: Bool) async {
        activeRefreshTaskID &+= 1
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        await performRefresh(mode: .explicit, forceLiveDiskVerification: forceLiveDiskVerification)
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
        scheduleCoalescedRefresh(mode: .coalescedRenderReady)
    }

    private func performRefresh(
        mode: RefreshMode,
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
            reset()
        }

        guard let loaded = store.loadedDocument, loaded.id == docID else {
            activeDocumentID = docID
            activeDocumentKey = DocumentReviewFormatting.documentKey(for: docID)
            activeRevisionToken = nil
            lastVerifiedDiskRevision = nil
            awaitingRenderedMarkdownRefresh = false
            clearTrackedSelections()
            state = ReviewInspectorState(
                document: nil,
                currentSelection: nil,
                selectedAnnotation: nil,
                isLoading: store.isLoadingDocument,
                operations: makeOperationState()
            )
            return
        }

        let previousRevision = activeRevisionToken?.revision
        if previousRevision != nil && previousRevision != loaded.contentRevision {
            clearTrackedSelections()
            resolvedAnchors = [:]
            lastAppliedHighlights = []
            lastAppliedHighlightPassageGeneration = nil
            lastVerifiedDiskRevision = nil
        }

        activeDocumentID = docID
        let docKey = DocumentReviewFormatting.documentKey(for: docID)
        activeDocumentKey = docKey
        awaitingRenderedMarkdownRefresh = false

        refreshGeneration &+= 1
        let expectedSession = sessionGeneration
        let expectedRefresh = refreshGeneration
        let loadedRevision = loaded.contentRevision
        let hadNonAvailableStateForSameRevision =
            state.document?.documentID == docKey
                && activeRevisionToken?.revision == loadedRevision
                && state.document?.availability.isAvailable == false

        // Show loading indicator without erasing an already displayed context for the same document.
        state = ReviewInspectorState(
            document: state.document?.documentID == docKey ? state.document : nil,
            currentSelection: state.document?.documentID == docKey ? state.currentSelection : nil,
            selectedAnnotation: selectedAnnotation,
            isLoading: true,
            operations: makeOperationState()
        )

        let library = store.library(for: docID.libraryID)
        let isOffline = store.offlineLibraryIDs.contains(docID.libraryID)
        let presentationMode = store.presentationMode
        let expectedSurface = DocumentReviewFormatting.expectedPassageSurface(
            presentationMode: presentationMode,
            format: loaded.format
        )
        let anchorSurface = expectedSurface.flatMap(DocumentReviewFormatting.anchorSurface(for:))

        // 1. Fetch authoritative ReviewDocumentState from ReviewInboxStore (never trusting stale cache alone).
        let freshReviewState: ReviewDocumentState?
        if let reviewInboxStore = store.reviewInboxStore {
            freshReviewState = await reviewInboxStore.documentState(for: docID)
        } else {
            freshReviewState = nil
        }

        guard isRefreshCurrent(
            session: expectedSession,
            refresh: expectedRefresh,
            documentID: docID,
            loadedRevision: loadedRevision
        ) else {
            return
        }

        // 2. Verify live disk bytes off MainActor during active review or explicit recovery,
        // avoiding redundant full-disk hashing on passive reads and already-verified coalesced refreshes.
        let isReviewActive = isReviewInspectorVisible(store: store)
            || (freshReviewState?.isPendingInInbox == true)
        let alreadyVerifiedThisRevision =
            lastVerifiedDiskRevision == VerifiedDiskRevision(documentID: docID, revision: loadedRevision)
        let shouldVerifyLiveDisk: Bool = {
            if forceLiveDiskVerification || hadNonAvailableStateForSameRevision {
                return true
            }
            guard isReviewActive else { return false }
            switch mode {
            case .explicit:
                return true
            case .coalescedSurfaceReady, .coalescedRenderReady:
                return !alreadyVerifiedThisRevision
            }
        }()

        let diskVerification: LiveDiskVerificationResult
        if let library, !isOffline {
            if shouldVerifyLiveDisk {
                let verified = await diskVerifier(docID, library, loadedRevision)
                guard isRefreshCurrent(
                    session: expectedSession,
                    refresh: expectedRefresh,
                    documentID: docID,
                    loadedRevision: loadedRevision
                ) else {
                    return
                }
                if case .matches(let liveRevision) = verified {
                    lastVerifiedDiskRevision = VerifiedDiskRevision(documentID: docID, revision: liveRevision)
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

        // Determine document availability and whether ReviewInboxStore authority matches live disk bytes.
        let (availability, authoritySynced, revisionToken, currentAuthority) = evaluateDocumentAvailability(
            diskVerification: diskVerification,
            loadedRevision: loadedRevision,
            reviewState: freshReviewState
        )

        activeRevisionToken = revisionToken

        // 3. Synchronize RevisionReviewStore observation for tracked docs only, and pin baseline
        // on actual review start without persisting untracked passive reads or prewriting twice.
        var revisionSnapshot: DocumentRevisionReviewSnapshot?
        if let revisionReviewStore = store.revisionReviewStore,
           let freshReviewState {
            let isTracked = await revisionReviewStore.hasTrackedRecord(for: docID)

            guard isRefreshCurrent(
                session: expectedSession,
                refresh: expectedRefresh,
                documentID: docID,
                loadedRevision: loadedRevision
            ) else {
                return
            }

            let shouldPinBaseline = availability.isAvailable
                && authoritySynced
                && currentAuthority != nil
                && shouldPinBaselineOnReviewStart(store: store, reviewState: freshReviewState)

            var hasExistingBaseline = false

            if isTracked {
                if freshReviewState.presence != .present {
                    _ = try? await revisionReviewStore.observeDocumentState(freshReviewState)

                    guard isRefreshCurrent(
                        session: expectedSession,
                        refresh: expectedRefresh,
                        documentID: docID,
                        loadedRevision: loadedRevision
                    ) else {
                        return
                    }
                } else if authoritySynced {
                    let existingSnapshot = await revisionReviewStore.reviewSnapshot(for: freshReviewState)

                    guard isRefreshCurrent(
                        session: expectedSession,
                        refresh: expectedRefresh,
                        documentID: docID,
                        loadedRevision: loadedRevision
                    ) else {
                        return
                    }

                    let isDeletedTombstone: Bool = {
                        if case .documentUnavailable(.deleted) = existingSnapshot.approvalStatus {
                            return true
                        }
                        return false
                    }()
                    hasExistingBaseline = !isDeletedTombstone && existingSnapshot.baseline != nil

                    if isDeletedTombstone || !shouldPinBaseline || hasExistingBaseline {
                        _ = try? await revisionReviewStore.observeDocumentState(freshReviewState)

                        guard isRefreshCurrent(
                            session: expectedSession,
                            refresh: expectedRefresh,
                            documentID: docID,
                            loadedRevision: loadedRevision
                        ) else {
                            return
                        }
                    }
                }
            }

            if shouldPinBaseline, !hasExistingBaseline, let currentAuthority {
                let baselineSource: String? = loaded.isTruncatedExcerpt ? nil : loaded.sourceText
                _ = try? await revisionReviewStore.captureBaselineIfNeeded(
                    for: freshReviewState,
                    expected: currentAuthority,
                    sourceText: baselineSource,
                    trigger: .reviewStarted
                )

                guard isRefreshCurrent(
                    session: expectedSession,
                    refresh: expectedRefresh,
                    documentID: docID,
                    loadedRevision: loadedRevision
                ) else {
                    return
                }
            }

            revisionSnapshot = await revisionReviewStore.reviewSnapshot(for: freshReviewState)
        }

        guard isRefreshCurrent(
            session: expectedSession,
            refresh: expectedRefresh,
            documentID: docID,
            loadedRevision: loadedRevision
        ) else {
            return
        }

        // 4. Load private notes and shared threads strictly for this single documentID (off MainActor actors).
        var storageLoadWarning: String?
        let privateNotes: [PrivateNote]
        do {
            privateNotes = try await store.privateNoteStore.notes(for: docID)
        } catch {
            privateNotes = []
            storageLoadWarning = "Could not load private notes: \(error.localizedDescription)"
        }

        let sharedThreads: [SharedCommentThread]
        do {
            sharedThreads = try await store.sharedCommentStore.threads(for: docID)
        } catch {
            sharedThreads = []
            let msg = "Could not load shared comments: \(error.localizedDescription)"
            storageLoadWarning = storageLoadWarning.map { "\($0) \(msg)" } ?? msg
        }

        guard isRefreshCurrent(
            session: expectedSession,
            refresh: expectedRefresh,
            documentID: docID,
            loadedRevision: loadedRevision
        ) else {
            return
        }

        cachedPrivateNotes = privateNotes
        cachedSharedThreads = sharedThreads

        if let selected = selectedAnnotation {
            let stillExists = privateNotes.contains { $0.id == selected.id && selected.kind == .privateNote }
                || sharedThreads.contains { $0.id == selected.id && selected.kind == .sharedComment }
            if !stillExists {
                selectedAnnotation = nil
            }
        }

        // 5. Gather visible text and resolve anchors off MainActor only when annotations exist.
        let hasAnnotations = !privateNotes.isEmpty || !sharedThreads.isEmpty
        let resolutions: [ReviewAnnotationTarget: ResolvedAnnotationAnchor]
        let isSurfacePending: Bool

        if hasAnnotations {
            let visibleTextResolution = await resolveVisibleTextForActiveSurface(
                store: store,
                loaded: loaded,
                expectedSurface: expectedSurface,
                anchorSurface: anchorSurface,
                privateNotes: privateNotes,
                sharedThreads: sharedThreads
            )

            guard isRefreshCurrent(
                session: expectedSession,
                refresh: expectedRefresh,
                documentID: docID,
                loadedRevision: loadedRevision
            ) else {
                return
            }

            switch visibleTextResolution {
            case .ready(let surface, let visibleText, let fallbackSurface, let fallbackText, let headings):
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
                resolutions = await DocumentReviewAnchorEngine.resolveBatchOffMain(
                    inputs: inputs,
                    activeSurface: surface,
                    visibleText: visibleText,
                    fallbackSurface: fallbackSurface,
                    fallbackVisibleText: fallbackText,
                    revision: loadedRevision,
                    headings: headings
                )
                isSurfacePending = false

            case .pendingSurface:
                resolutions = [:]
                isSurfacePending = true

            case .unavailable(let detail):
                var unavailableMap: [ReviewAnnotationTarget: ResolvedAnnotationAnchor] = [:]
                for note in privateNotes {
                    let target = ReviewAnnotationTarget(id: note.id, kind: .privateNote)
                    unavailableMap[target] = ResolvedAnnotationAnchor(
                        resolution: .missing,
                        status: .missing(detail: detail),
                        navigableRange: nil
                    )
                }
                for thread in sharedThreads {
                    let target = ReviewAnnotationTarget(id: thread.id, kind: .sharedComment)
                    unavailableMap[target] = ResolvedAnnotationAnchor(
                        resolution: .missing,
                        status: .missing(detail: detail),
                        navigableRange: nil
                    )
                }
                resolutions = unavailableMap
                isSurfacePending = false
            }

            guard isRefreshCurrent(
                session: expectedSession,
                refresh: expectedRefresh,
                documentID: docID,
                loadedRevision: loadedRevision
            ) else {
                return
            }
        } else {
            resolutions = [:]
            isSurfacePending = false
        }

        resolvedAnchors = resolutions

        if let storageLoadWarning, activeFailure == nil {
            activeFailure = ReviewInspectorFailure(
                documentID: docKey,
                scope: .general,
                message: storageLoadWarning
            )
        }

        // 6. Build immutable presentation state and publish.
        let documentContext = buildDocumentContext(
            store: store,
            docID: docID,
            docKey: docKey,
            loaded: loaded,
            availability: availability,
            authoritySynced: authoritySynced,
            revisionToken: revisionToken,
            reviewState: freshReviewState,
            revisionSnapshot: revisionSnapshot,
            privateNotes: privateNotes,
            sharedThreads: sharedThreads,
            resolutions: resolutions,
            isSurfacePending: isSurfacePending,
            anchorSurface: anchorSurface
        )

        let syncedSelection = buildSelectionContext(
            from: store.passageSelection.selectionSummary,
            store: store,
            docID: docID,
            docKey: docKey,
            loaded: loaded,
            revisionToken: revisionToken,
            availability: availability,
            expectedSurface: expectedSurface,
            anchorSurface: anchorSurface
        )

        state = ReviewInspectorState(
            document: documentContext,
            currentSelection: syncedSelection,
            selectedAnnotation: selectedAnnotation,
            isLoading: isSurfacePending,
            operations: makeOperationState()
        )

        // 7. Sync highlights on the active reader surface (skipping redundant repaints).
        syncHighlightsIfReady(store: store, loaded: loaded, expectedSurface: expectedSurface)
    }

    public func reset() {
        sessionGeneration &+= 1
        refreshGeneration &+= 1
        highlightGeneration &+= 1
        cancelAllTasks()

        activeDocumentID = nil
        activeDocumentKey = nil
        activeRevisionToken = nil
        lastVerifiedDiskRevision = nil
        awaitingRenderedMarkdownRefresh = false

        selectedAnnotation = nil
        resolvedAnchors = [:]
        cachedPrivateNotes = []
        cachedSharedThreads = []
        lastAppliedHighlights = []
        lastAppliedHighlightPassageGeneration = nil

        inFlightOperationIDs.removeAll()
        completedOperationOrder.removeAll()
        completedOperationIDs.removeAll()
        activeFailure = nil
        clearTrackedSelections()

        comparison = nil
        state = .empty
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
                state = ReviewInspectorState(
                    document: state.document,
                    currentSelection: nil,
                    selectedAnnotation: state.selectedAnnotation,
                    isLoading: state.isLoading,
                    operations: state.operations
                )
            }

        case .surfaceReset(let generation, _):
            pruneTrackedSelections(olderThanOrEqualTo: generation)
            lastAppliedHighlights = []
            lastAppliedHighlightPassageGeneration = nil
            if state.currentSelection != nil {
                state = ReviewInspectorState(
                    document: state.document,
                    currentSelection: nil,
                    selectedAnnotation: state.selectedAnnotation,
                    isLoading: state.isLoading,
                    operations: state.operations
                )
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
            scheduleCoalescedRefresh(mode: .coalescedSurfaceReady)

        case .selectionActionRequested(_, let summary):
            updateSelectionFromSummary(summary, store: store)
            if state.currentSelection != nil {
                store.showOutline = true
                store.selectedInspectorTab = .review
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
            state = ReviewInspectorState(
                document: state.document,
                currentSelection: selection,
                selectedAnnotation: state.selectedAnnotation,
                isLoading: state.isLoading,
                operations: state.operations
            )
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

    private func performCompareWithBaseline(
        documentKey: String,
        expectedRevision: ReviewRevisionToken
    ) async {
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
                    message: "Baseline comparison is unavailable for truncated preview files."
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
                    message: "Baseline source snapshot is unavailable for comparison."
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
                priorLabel: "\(DocumentReviewFormatting.baselineLabel(for: baseline.trigger)) (\(priorShort))",
                currentLabel: "Current Revision (\(currentShort))"
            )
            clearVersionFailureIfPresent(documentKey: documentKey)
        }
    }

    private func performSelectBaseline(
        operationID: UUID,
        documentKey: String,
        baselineID: String
    ) async {
        let session = sessionGeneration
        guard let currentBaseline = state.document?.version.baseline,
              state.document?.documentID == documentKey else {
            failOperation(
                operationID,
                documentKey: documentKey,
                scope: .version,
                message: "No pinned baseline is available for this document."
            )
            return
        }

        guard session == sessionGeneration else { return }
        if currentBaseline.id == baselineID {
            completeOperation(operationID)
        } else {
            failOperation(
                operationID,
                documentKey: documentKey,
                scope: .version,
                message: "The selected baseline is no longer available."
            )
        }
    }

    private func performAdvanceBaseline(
        operationID: UUID,
        documentKey: String,
        expectedRevision: ReviewRevisionToken
    ) async {
        let session = sessionGeneration
        guard let store else {
            failOperation(operationID, documentKey: documentKey, scope: .version, message: "Workspace is unavailable.")
            return
        }
        guard let revisionReviewStore = store.revisionReviewStore else {
            failOperation(
                operationID,
                documentKey: documentKey,
                scope: .version,
                message: "Revision review storage is unavailable."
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
            failOperation(operationID, documentKey: documentKey, scope: .version, message: message)
            await refresh(forceLiveDiskVerification: true)

        case .success(let context):
            guard let reviewState = context.reviewState,
                  let authority = context.authority else {
                failOperation(
                    operationID,
                    documentKey: documentKey,
                    scope: .version,
                    message: "Review authority is unavailable for this revision."
                )
                return
            }

            let sourceText: String? = context.loaded.isTruncatedExcerpt ? nil : context.loaded.sourceText
            do {
                let result = try await revisionReviewStore.advanceBaseline(
                    for: reviewState,
                    expected: authority,
                    sourceText: sourceText
                )
                guard session == sessionGeneration else { return }
                switch result {
                case .advanced:
                    completeOperation(operationID)
                    await refresh()
                case .rejected(let rejection):
                    triggerRescanIfStale(rejection: rejection, libraryID: context.documentID.libraryID)
                    failOperation(
                        operationID,
                        documentKey: documentKey,
                        scope: .version,
                        message: DocumentReviewFormatting.rejectionMessage(rejection)
                    )
                    await refresh()
                }
            } catch {
                guard session == sessionGeneration else { return }
                failOperation(
                    operationID,
                    documentKey: documentKey,
                    scope: .version,
                    message: "Could not advance review baseline: \(error.localizedDescription)"
                )
            }
        }
    }

    // MARK: - Human Approval Actions (Distinct from Reading, Inbox & Thread Resolution)

    private func performApproveCurrentRevision(
        operationID: UUID,
        documentKey: String,
        expectedRevision: ReviewRevisionToken
    ) async {
        let session = sessionGeneration
        guard let store else {
            failOperation(operationID, documentKey: documentKey, scope: .version, message: "Workspace is unavailable.")
            return
        }
        guard let revisionReviewStore = store.revisionReviewStore else {
            failOperation(
                operationID,
                documentKey: documentKey,
                scope: .version,
                message: "Revision approval storage is unavailable."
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
            failOperation(operationID, documentKey: documentKey, scope: .version, message: message)
            await refresh(forceLiveDiskVerification: true)

        case .success(let context):
            guard let reviewState = context.reviewState,
                  let authority = context.authority else {
                failOperation(
                    operationID,
                    documentKey: documentKey,
                    scope: .version,
                    message: "Cannot approve until this revision is tracked in the review store."
                )
                return
            }

            do {
                let result = try await revisionReviewStore.approveByHuman(
                    for: reviewState,
                    expected: authority
                )
                guard session == sessionGeneration else { return }
                switch result {
                case .approved:
                    completeOperation(operationID)
                    await refresh()
                case .rejected(let rejection):
                    triggerRescanIfStale(rejection: rejection, libraryID: context.documentID.libraryID)
                    failOperation(
                        operationID,
                        documentKey: documentKey,
                        scope: .version,
                        message: DocumentReviewFormatting.rejectionMessage(rejection)
                    )
                    await refresh()
                }
            } catch {
                guard session == sessionGeneration else { return }
                failOperation(
                    operationID,
                    documentKey: documentKey,
                    scope: .version,
                    message: "Could not save revision approval: \(error.localizedDescription)"
                )
            }
        }
    }

    private func performRevokeApproval(
        operationID: UUID,
        documentKey: String,
        expectedRevision: ReviewRevisionToken
    ) async {
        let session = sessionGeneration
        guard let store else {
            failOperation(operationID, documentKey: documentKey, scope: .version, message: "Workspace is unavailable.")
            return
        }
        guard let revisionReviewStore = store.revisionReviewStore else {
            failOperation(
                operationID,
                documentKey: documentKey,
                scope: .version,
                message: "Revision approval storage is unavailable."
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
            failOperation(operationID, documentKey: documentKey, scope: .version, message: message)
            await refresh(forceLiveDiskVerification: true)

        case .success(let context):
            guard let reviewState = context.reviewState,
                  let authority = context.authority else {
                failOperation(
                    operationID,
                    documentKey: documentKey,
                    scope: .version,
                    message: "Review authority is unavailable for this revision."
                )
                return
            }

            do {
                let result = try await revisionReviewStore.revokeApprovalByHuman(
                    for: reviewState,
                    expected: authority
                )
                guard session == sessionGeneration else { return }
                switch result {
                case .revoked, .notCurrentlyApproved:
                    completeOperation(operationID)
                    await refresh()
                case .rejected(let rejection):
                    triggerRescanIfStale(rejection: rejection, libraryID: context.documentID.libraryID)
                    failOperation(
                        operationID,
                        documentKey: documentKey,
                        scope: .version,
                        message: DocumentReviewFormatting.rejectionMessage(rejection)
                    )
                    await refresh()
                }
            } catch {
                guard session == sessionGeneration else { return }
                failOperation(
                    operationID,
                    documentKey: documentKey,
                    scope: .version,
                    message: "Could not revoke revision approval: \(error.localizedDescription)"
                )
            }
        }
    }

    // MARK: - Reading & Inbox Actions (Distinct from Human Approval & Thread Resolution)

    private func performMarkRevisionRead(
        operationID: UUID,
        documentKey: String,
        expectedRevision: ReviewRevisionToken
    ) async {
        let session = sessionGeneration
        guard let store, let reviewInboxStore = store.reviewInboxStore else {
            failOperation(operationID, documentKey: documentKey, scope: .version, message: "Review store is unavailable.")
            return
        }

        switch await verifyAuthoritativeContext(
            expectedDocumentKey: documentKey,
            expectedRevision: expectedRevision,
            requireReviewAuthority: true
        ) {
        case .failure(let message):
            guard session == sessionGeneration else { return }
            failOperation(operationID, documentKey: documentKey, scope: .version, message: message)
            await refresh(forceLiveDiskVerification: true)

        case .success(let context):
            let sourceText: String? = context.loaded.isTruncatedExcerpt ? nil : context.loaded.sourceText
            do {
                let result = try await reviewInboxStore.markRead(
                    documentID: context.documentID,
                    expectedRevision: context.liveRevision,
                    sourceText: sourceText
                )
                guard session == sessionGeneration else { return }
                await handleInboxActionResult(
                    result,
                    operationID: operationID,
                    documentID: context.documentID,
                    documentKey: documentKey
                )
            } catch {
                guard session == sessionGeneration else { return }
                failOperation(
                    operationID,
                    documentKey: documentKey,
                    scope: .version,
                    message: "Could not mark revision read: \(error.localizedDescription)"
                )
            }
        }
    }

    private func performMarkInboxReviewed(
        operationID: UUID,
        documentKey: String,
        expectedRevision: ReviewRevisionToken
    ) async {
        let session = sessionGeneration
        guard let store, let reviewInboxStore = store.reviewInboxStore else {
            failOperation(operationID, documentKey: documentKey, scope: .version, message: "Review store is unavailable.")
            return
        }

        switch await verifyAuthoritativeContext(
            expectedDocumentKey: documentKey,
            expectedRevision: expectedRevision,
            requireReviewAuthority: true
        ) {
        case .failure(let message):
            guard session == sessionGeneration else { return }
            failOperation(operationID, documentKey: documentKey, scope: .version, message: message)
            await refresh(forceLiveDiskVerification: true)

        case .success(let context):
            do {
                let result = try await reviewInboxStore.markReviewed(
                    documentID: context.documentID,
                    expectedRevision: context.liveRevision
                )
                guard session == sessionGeneration else { return }
                await handleInboxActionResult(
                    result,
                    operationID: operationID,
                    documentID: context.documentID,
                    documentKey: documentKey
                )
            } catch {
                guard session == sessionGeneration else { return }
                failOperation(
                    operationID,
                    documentKey: documentKey,
                    scope: .version,
                    message: "Could not mark Inbox item reviewed: \(error.localizedDescription)"
                )
            }
        }
    }

    private func performReopenInboxReview(
        operationID: UUID,
        documentKey: String,
        expectedRevision: ReviewRevisionToken
    ) async {
        let session = sessionGeneration
        guard let store, let reviewInboxStore = store.reviewInboxStore else {
            failOperation(operationID, documentKey: documentKey, scope: .version, message: "Review store is unavailable.")
            return
        }

        switch await verifyAuthoritativeContext(
            expectedDocumentKey: documentKey,
            expectedRevision: expectedRevision,
            requireReviewAuthority: true
        ) {
        case .failure(let message):
            guard session == sessionGeneration else { return }
            failOperation(operationID, documentKey: documentKey, scope: .version, message: message)
            await refresh(forceLiveDiskVerification: true)

        case .success(let context):
            do {
                let result = try await reviewInboxStore.markUnreviewed(
                    documentID: context.documentID,
                    expectedRevision: context.liveRevision
                )
                guard session == sessionGeneration else { return }
                await handleInboxActionResult(
                    result,
                    operationID: operationID,
                    documentID: context.documentID,
                    documentKey: documentKey
                )
            } catch {
                guard session == sessionGeneration else { return }
                failOperation(
                    operationID,
                    documentKey: documentKey,
                    scope: .version,
                    message: "Could not reopen Inbox review: \(error.localizedDescription)"
                )
            }
        }
    }

    private func handleInboxActionResult(
        _ result: ReviewActionResult,
        operationID: UUID,
        documentID: DocumentID,
        documentKey: String
    ) async {
        switch result {
        case .applied:
            await store?.refreshReviewInboxFromStore()
            completeOperation(operationID)
            await refresh()
        case .rejected(let rejection):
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

        guard session == sessionGeneration else {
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
        do {
            let createdTarget: ReviewAnnotationTarget
            switch request.audience {
            case .privateNote:
                let note = try await store.privateNoteStore.createNote(
                    documentID: context.documentID,
                    anchor: anchor,
                    body: trimmedBody
                )
                createdTarget = ReviewAnnotationTarget(id: note.id, kind: .privateNote)

            case .sharedComment:
                let thread = try await store.sharedCommentStore.startThread(
                    documentID: context.documentID,
                    anchor: anchor,
                    body: trimmedBody
                )
                createdTarget = ReviewAnnotationTarget(id: thread.id, kind: .sharedComment)
            }

            guard session == sessionGeneration else { return }

            // Pin baseline on first comment without overwriting any existing baseline.
            if let revisionReviewStore = store.revisionReviewStore,
               let reviewState = context.reviewState,
               let authority = context.authority {
                let sourceText: String? = context.loaded.isTruncatedExcerpt ? nil : context.loaded.sourceText
                _ = try? await revisionReviewStore.captureBaselineIfNeeded(
                    for: reviewState,
                    expected: authority,
                    sourceText: sourceText,
                    trigger: .commentCreated
                )
            }

            guard session == sessionGeneration else { return }
            selectedAnnotation = createdTarget
            completeOperation(request.operationID)
            await refresh()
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
              let docID = verifyMutableDocument(documentKey: request.documentID, operationID: request.operationID, scope: scope) else {
            return
        }

        do {
            _ = try await store.privateNoteStore.updateNote(
                documentID: docID,
                noteID: request.noteID,
                body: request.body
            )
            guard session == sessionGeneration else { return }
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
              let docID = verifyMutableDocument(documentKey: request.documentID, operationID: request.operationID, scope: scope) else {
            return
        }

        do {
            _ = try await store.sharedCommentStore.reply(
                documentID: docID,
                threadID: request.threadID,
                body: trimmed,
                author: .human
            )
            guard session == sessionGeneration else { return }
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
              let docID = verifyMutableDocument(documentKey: documentKey, operationID: operationID, scope: scope) else {
            return
        }

        do {
            if isResolved {
                _ = try await store.sharedCommentStore.resolveThread(
                    documentID: docID,
                    threadID: threadID
                )
            } else {
                _ = try await store.sharedCommentStore.reopenThread(
                    documentID: docID,
                    threadID: threadID
                )
            }
            guard session == sessionGeneration else { return }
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

        guard session == sessionGeneration else {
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
            switch request.target.kind {
            case .privateNote:
                _ = try await store.privateNoteStore.reattachAnchor(
                    documentID: context.documentID,
                    noteID: request.target.id,
                    anchor: anchor
                )
            case .sharedComment:
                _ = try await store.sharedCommentStore.reattachAnchor(
                    documentID: context.documentID,
                    threadID: request.target.id,
                    anchor: anchor
                )
            }
            guard session == sessionGeneration else { return }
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
              let docID = verifyMutableDocument(documentKey: documentKey, operationID: operationID, scope: targetScope) else {
            return
        }

        do {
            switch target.kind {
            case .privateNote:
                try await store.privateNoteStore.deleteNote(
                    documentID: docID,
                    noteID: target.id
                )
            case .sharedComment:
                try await store.sharedCommentStore.deleteThread(
                    documentID: docID,
                    threadID: target.id
                )
            }
            guard session == sessionGeneration else { return }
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
            lastVerifiedDiskRevision = VerifiedDiskRevision(documentID: docID, revision: revision)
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
    ) -> DocumentID? {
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

        guard store.library(for: docID.libraryID) != nil,
              !store.offlineLibraryIDs.contains(docID.libraryID) else {
            failOperation(
                operationID,
                documentKey: documentKey,
                scope: scope,
                message: "This document’s library is currently unavailable."
            )
            return nil
        }

        return docID
    }

    // MARK: - On-Demand Selection Snapshot & Anchor Capture

    private func captureVerifiedAnchor(
        selectionID: String,
        documentID: DocumentID,
        revision: ReviewRevisionToken,
        loaded: LoadedDocument,
        liveRevision: String,
        store: AppStore
    ) async -> VerificationOutcome<TextQuoteAnchor> {
        guard !loaded.isTruncatedExcerpt else {
            return .failure("Annotations are unavailable for truncated preview excerpts.")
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
        anchorSurface: AnchorSurfaceKind?,
        privateNotes: [PrivateNote],
        sharedThreads: [SharedCommentThread]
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
                awaitingRenderedMarkdownRefresh = true
                return .pendingSurface
            }
            return .unavailable(detail: "Rendered view is unavailable for this document.")

        case .markdownSource:
            guard !loaded.isTruncatedExcerpt else {
                return .unavailable(detail: "Passage anchoring is unavailable for truncated preview excerpts.")
            }
            let rendered = currentRenderedDocument(for: loaded, in: store)
            if rendered == nil,
               loaded.canRenderRichMarkdown,
               store.isRenderingDocument || isRenderedDocumentStale(for: loaded, in: store) {
                let hasRenderedSurfaceAnnotation =
                    privateNotes.contains { $0.anchor.surface == .renderedMarkdown }
                        || sharedThreads.contains { $0.anchor.surface == .renderedMarkdown }
                if hasRenderedSurfaceAnnotation {
                    awaitingRenderedMarkdownRefresh = true
                }
            }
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

    private func buildHighlights() -> [PassageHighlight] {
        var highlights: [PassageHighlight] = []
        highlights.reserveCapacity(cachedPrivateNotes.count + cachedSharedThreads.count)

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
        let highlights = buildHighlights()
        if highlights.isEmpty && bridge.persistentHighlights.isEmpty {
            lastAppliedHighlights = []
            lastAppliedHighlightPassageGeneration = passageGeneration
            return
        }
        if highlights == lastAppliedHighlights && lastAppliedHighlightPassageGeneration == passageGeneration {
            return
        }

        highlightGeneration &+= 1
        let expectedHighlightGen = highlightGeneration
        let expectedSession = sessionGeneration
        highlightSyncTask?.cancel()
        highlightSyncTask = Task { @MainActor [weak self] in
            guard let self, let store = self.store else { return }
            defer {
                if self.highlightGeneration == expectedHighlightGen {
                    self.highlightSyncTask = nil
                }
            }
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
        state = ReviewInspectorState(
            document: state.document,
            currentSelection: state.currentSelection,
            selectedAnnotation: selectedAnnotation,
            isLoading: state.isLoading,
            operations: state.operations
        )
        let expectedSurface = DocumentReviewFormatting.expectedPassageSurface(
            presentationMode: store.presentationMode,
            format: loaded.format
        )
        syncHighlightsIfReady(store: store, loaded: loaded, expectedSurface: expectedSurface)
    }

    // MARK: - Presentation State Mapping

    private func evaluateDocumentAvailability(
        diskVerification: LiveDiskVerificationResult,
        loadedRevision: String,
        reviewState: ReviewDocumentState?
    ) -> (
        availability: ReviewDocumentAvailability,
        authoritySynced: Bool,
        revisionToken: ReviewRevisionToken,
        authority: DocumentRevisionAuthority?
    ) {
        switch diskVerification {
        case .unavailable(let reason):
            let generation = reviewState?.revisionGeneration ?? 0
            return (
                .unavailable(reason: reason),
                false,
                ReviewRevisionToken(revision: loadedRevision, revisionGeneration: generation),
                nil
            )

        case .staleOnDisk(let liveDiskRevision):
            let generation = reviewState?.revisionGeneration ?? 0
            let shortLive = DocumentReviewFormatting.shortRevision(liveDiskRevision)
            return (
                .staleOnDisk(
                    detail: "This file changed on disk (now \(shortLive)). Wait for reload before approving or changing review state."
                ),
                false,
                ReviewRevisionToken(revision: loadedRevision, revisionGeneration: generation),
                nil
            )

        case .matches(let liveRevision):
            guard let reviewState else {
                return (
                    .available,
                    false,
                    ReviewRevisionToken(revision: liveRevision, revisionGeneration: 0),
                    nil
                )
            }

            if reviewState.presence != .present {
                return (
                    .unavailable(reason: DocumentReviewFormatting.presenceMessage(reviewState.presence)),
                    false,
                    ReviewRevisionToken(revision: liveRevision, revisionGeneration: reviewState.revisionGeneration),
                    nil
                )
            }

            if reviewState.currentRevision != liveRevision {
                return (
                    .staleOnDisk(detail: "Review state is still syncing with the latest revision on disk."),
                    false,
                    ReviewRevisionToken(revision: liveRevision, revisionGeneration: reviewState.revisionGeneration),
                    nil
                )
            }

            let authority = DocumentRevisionAuthority(reviewState: reviewState)
            return (
                .available,
                true,
                ReviewRevisionToken(revision: authority.revision, revisionGeneration: authority.revisionGeneration),
                authority
            )
        }
    }

    private func buildDocumentContext(
        store: AppStore,
        docID: DocumentID,
        docKey: String,
        loaded: LoadedDocument,
        availability: ReviewDocumentAvailability,
        authoritySynced: Bool,
        revisionToken: ReviewRevisionToken,
        reviewState: ReviewDocumentState?,
        revisionSnapshot: DocumentRevisionReviewSnapshot?,
        privateNotes: [PrivateNote],
        sharedThreads: [SharedCommentThread],
        resolutions: [ReviewAnnotationTarget: ResolvedAnnotationAnchor],
        isSurfacePending: Bool,
        anchorSurface: AnchorSurfaceKind?
    ) -> ReviewDocumentContext {
        let now = Date()
        let title = (reviewState?.title.isEmpty == false ? reviewState?.title : nil)
            ?? loaded.outline.first?.title
            ?? docID.fileName

        let version = buildVersionSummary(
            store: store,
            loaded: loaded,
            availability: availability,
            authoritySynced: authoritySynced,
            revisionToken: revisionToken,
            reviewState: reviewState,
            revisionSnapshot: revisionSnapshot,
            now: now
        )

        let surfaceAllowsAnnotations = availability.isAvailable && anchorSurface != nil && !loaded.isTruncatedExcerpt

        let items = buildAnnotationItems(
            privateNotes: privateNotes,
            sharedThreads: sharedThreads,
            resolutions: resolutions,
            isSurfacePending: isSurfacePending,
            availability: availability,
            canReattachOnSurface: surfaceAllowsAnnotations,
            now: now
        )

        let sharedNotice = buildSharedAudienceNotice(
            store: store,
            libraryID: docID.libraryID,
            loaded: loaded,
            anchorSurface: anchorSurface
        )

        return ReviewDocumentContext(
            documentID: docKey,
            title: title,
            format: loaded.format,
            availability: availability,
            version: version,
            items: items,
            canCreatePrivateNote: surfaceAllowsAnnotations,
            canCreateSharedComment: surfaceAllowsAnnotations,
            sharedAudienceNotice: sharedNotice
        )
    }

    private func buildVersionSummary(
        store: AppStore,
        loaded: LoadedDocument,
        availability: ReviewDocumentAvailability,
        authoritySynced: Bool,
        revisionToken: ReviewRevisionToken,
        reviewState: ReviewDocumentState?,
        revisionSnapshot: DocumentRevisionReviewSnapshot?,
        now: Date
    ) -> ReviewVersionSummary {
        // 1. Human approval presentation (strictly distinct from reading, inbox review, and resolution).
        let approval: ReviewApprovalPresentation
        let canApprove: Bool

        switch availability {
        case .staleOnDisk(let detail):
            approval = .staleRevision(detail: detail)
            canApprove = false
        case .unavailable(let reason):
            approval = .unavailable(reason: reason)
            canApprove = false
        case .available:
            if store.revisionReviewStore == nil {
                approval = .unavailable(reason: "Revision approval storage is unavailable.")
                canApprove = false
            } else if store.reviewInboxStore == nil {
                approval = .unavailable(reason: "Review store is unavailable.")
                canApprove = false
            } else if reviewState == nil {
                approval = .unavailable(reason: "Waiting for review store to index this document’s revision.")
                canApprove = false
            } else if !authoritySynced {
                approval = .staleRevision(detail: "Review store is still syncing with the latest revision on disk.")
                canApprove = false
            } else if let snapshot = revisionSnapshot {
                switch snapshot.approvalStatus {
                case .approved(let record):
                    let approvedToken = ReviewRevisionToken(
                        revision: record.authority.revision,
                        revisionGeneration: record.authority.revisionGeneration
                    )
                    approval = .approved(
                        revision: approvedToken,
                        approvedAtLabel: DocumentReviewFormatting.formatTimestamp(record.approvedAt, relativeTo: now),
                        canRevoke: true
                    )
                    canApprove = false

                case .notApproved:
                    approval = .notApproved
                    canApprove = true

                case .invalidatedByChange(let previousApproval, let current):
                    let prevToken = ReviewRevisionToken(
                        revision: previousApproval.authority.revision,
                        revisionGeneration: previousApproval.authority.revisionGeneration
                    )
                    let detail: String? = previousApproval.authority.revision == current.revision
                        ? "Content reverted to \(prevToken.displayLabel) in a newer revision; fresh human approval is required."
                        : nil
                    approval = .invalidatedByChange(
                        previousRevisionLabel: prevToken.displayLabel,
                        approvedAtLabel: DocumentReviewFormatting.formatTimestamp(
                            previousApproval.approvedAt,
                            relativeTo: now
                        ),
                        detail: detail
                    )
                    canApprove = true

                case .staleAuthority(_, let lastObserved):
                    approval = .staleRevision(
                        detail: "A newer revision (\(DocumentReviewFormatting.shortRevision(lastObserved.revision))) has already been observed."
                    )
                    canApprove = false

                case .documentUnavailable(let presence):
                    approval = .unavailable(reason: DocumentReviewFormatting.presenceMessage(presence))
                    canApprove = false
                }
            } else {
                approval = .notApproved
                canApprove = true
            }
        }

        // 2. Pinned review baseline (independent of M2 last-read diff).
        let isStaleInRevisionStore: Bool
        if case .staleAuthority = revisionSnapshot?.approvalStatus {
            isStaleInRevisionStore = true
        } else {
            isStaleInRevisionStore = false
        }

        let baselineSummary: ReviewBaselineSummary?
        let baselineOptions: [ReviewBaselineOption]
        let canAdvanceBaseline: Bool

        if let baselineMeta = revisionSnapshot?.baseline, let snapshot = revisionSnapshot {
            let baselineToken = ReviewRevisionToken(
                revision: baselineMeta.authority.revision,
                revisionGeneration: baselineMeta.authority.revisionGeneration
            )
            let baselineID = "\(baselineMeta.authority.revision):\(baselineMeta.authority.revisionGeneration)"
            let label = DocumentReviewFormatting.baselineLabel(for: baselineMeta.trigger)
            let capturedLabel = DocumentReviewFormatting.formatTimestamp(baselineMeta.capturedAt, relativeTo: now)

            let comparisonUnavailableReason: String?
            if !availability.isAvailable {
                comparisonUnavailableReason = availability.bannerMessage
            } else if !authoritySynced {
                comparisonUnavailableReason = "Review store is syncing with the latest revision on disk."
            } else if isStaleInRevisionStore {
                comparisonUnavailableReason = "A newer revision has already been observed."
            } else if loaded.isTruncatedExcerpt {
                comparisonUnavailableReason = "Baseline comparison is unavailable for truncated preview files."
            } else if let reason = baselineMeta.snapshotUnavailableReason {
                comparisonUnavailableReason = DocumentReviewFormatting.unavailableComparisonMessage(for: reason)
            } else if !baselineMeta.hasRetainedSnapshot {
                comparisonUnavailableReason = "Baseline source snapshot was not retained."
            } else {
                comparisonUnavailableReason = nil
            }

            let canCompare = (comparisonUnavailableReason == nil)
            baselineSummary = ReviewBaselineSummary(
                id: baselineID,
                label: label,
                revision: baselineToken,
                capturedAtLabel: capturedLabel,
                hasChangesSinceBaseline: snapshot.hasChangesSinceBaseline,
                revertedToBaselineContent: snapshot.hasRevertedToBaselineContent,
                canCompare: canCompare,
                comparisonUnavailableReason: comparisonUnavailableReason
            )
            baselineOptions = [
                ReviewBaselineOption(
                    id: baselineID,
                    title: label,
                    revision: baselineToken,
                    detail: capturedLabel,
                    isSelected: true,
                    canSelect: false
                )
            ]
            canAdvanceBaseline = availability.isAvailable
                && authoritySynced
                && !isStaleInRevisionStore
                && store.revisionReviewStore != nil
                && snapshot.hasChangesSinceBaseline
        } else {
            baselineSummary = nil
            baselineOptions = []
            canAdvanceBaseline = availability.isAvailable
                && authoritySynced
                && !isStaleInRevisionStore
                && store.revisionReviewStore != nil
        }

        // 3. Per-revision reading status (distinct from inbox review & approval).
        let readingStatus: ReviewReadingStatus
        let canMarkRead: Bool
        if let reviewState, reviewState.presence == .present, authoritySynced {
            if reviewState.isCurrentRevisionRead {
                readingStatus = .read
                canMarkRead = false
            } else {
                readingStatus = .unread
                canMarkRead = availability.isAvailable
            }
        } else {
            readingStatus = .untracked
            canMarkRead = false
        }

        // 4. Inbox review status (distinct from reading status, thread resolution & approval).
        let inboxStatus: ReviewInboxStatus
        let canMarkInboxReviewed: Bool
        let canReopenInboxReview: Bool
        if let reviewState, reviewState.presence == .present, authoritySynced {
            switch reviewState.status {
            case .baseline:
                inboxStatus = .untracked
                canMarkInboxReviewed = false
                canReopenInboxReview = false
            case .unread, .readPendingReview:
                inboxStatus = .pendingReview
                canMarkInboxReviewed = availability.isAvailable
                canReopenInboxReview = false
            case .reviewed:
                inboxStatus = .reviewed
                canMarkInboxReviewed = false
                canReopenInboxReview = availability.isAvailable
            }
        } else {
            inboxStatus = .untracked
            canMarkInboxReviewed = false
            canReopenInboxReview = false
        }

        return ReviewVersionSummary(
            currentRevision: revisionToken,
            baseline: baselineSummary,
            baselineOptions: baselineOptions,
            canAdvanceBaselineToCurrent: canAdvanceBaseline,
            approval: approval,
            canApproveCurrentRevision: canApprove,
            readingStatus: readingStatus,
            inboxReviewStatus: inboxStatus,
            canMarkRead: canMarkRead,
            canMarkInboxReviewed: canMarkInboxReviewed,
            canReopenInboxReview: canReopenInboxReview
        )
    }

    private func buildAnnotationItems(
        privateNotes: [PrivateNote],
        sharedThreads: [SharedCommentThread],
        resolutions: [ReviewAnnotationTarget: ResolvedAnnotationAnchor],
        isSurfacePending: Bool,
        availability: ReviewDocumentAvailability,
        canReattachOnSurface: Bool,
        now: Date
    ) -> [ReviewAnnotationItem] {
        struct SortableEntry {
            let location: Int
            let createdAt: Date
            let idString: String
            let item: ReviewAnnotationItem
        }

        var entries: [SortableEntry] = []
        entries.reserveCapacity(privateNotes.count + sharedThreads.count)

        for note in privateNotes {
            let target = ReviewAnnotationTarget(id: note.id, kind: .privateNote)
            let resolved = resolutions[target]
            let anchorStatus: ReviewAnchorStatus
            let canNavigate: Bool
            if let resolved {
                anchorStatus = resolved.status
                canNavigate = resolved.navigableRange != nil
            } else if isSurfacePending {
                anchorStatus = .attached(locationLabel: "Locating…")
                canNavigate = false
            } else {
                anchorStatus = .missing(detail: "Quoted passage was not found in this revision.")
                canNavigate = false
            }

            let item = ReviewPrivateNoteItem(
                id: note.id,
                quote: note.anchor.quote,
                body: note.body,
                anchorStatus: anchorStatus,
                anchoredRevisionLabel: DocumentReviewFormatting.shortRevision(note.anchor.anchoredRevision),
                timestampLabel: DocumentReviewFormatting.formatTimestamp(note.updatedAt, relativeTo: now),
                canNavigate: canNavigate,
                canEdit: availability.isAvailable,
                canReattach: canReattachOnSurface,
                canDelete: availability.isAvailable
            )

            entries.append(
                SortableEntry(
                    location: resolved?.navigableRange?.location ?? note.anchor.utf16Range.location,
                    createdAt: note.createdAt,
                    idString: note.id.uuidString,
                    item: .privateNote(item)
                )
            )
        }

        for thread in sharedThreads {
            let target = ReviewAnnotationTarget(id: thread.id, kind: .sharedComment)
            let resolved = resolutions[target]
            let anchorStatus: ReviewAnchorStatus
            let canNavigate: Bool
            if let resolved {
                anchorStatus = resolved.status
                canNavigate = resolved.navigableRange != nil
            } else if isSurfacePending {
                anchorStatus = .attached(locationLabel: "Locating…")
                canNavigate = false
            } else {
                anchorStatus = .missing(detail: "Quoted passage was not found in this revision.")
                canNavigate = false
            }

            let messages = thread.messages.map { message in
                ReviewThreadMessageItem(
                    id: message.id,
                    author: message.author == .human ? .human : .agent,
                    body: message.body,
                    timestampLabel: DocumentReviewFormatting.formatTimestamp(message.createdAt, relativeTo: now)
                )
            }

            let item = ReviewSharedThreadItem(
                id: thread.id,
                quote: thread.anchor.quote,
                messages: messages,
                anchorStatus: anchorStatus,
                anchoredRevisionLabel: DocumentReviewFormatting.shortRevision(thread.anchor.anchoredRevision),
                isResolved: thread.isResolved,
                resolvedAtLabel: thread.resolvedAt.map {
                    DocumentReviewFormatting.formatTimestamp($0, relativeTo: now)
                },
                updatedAtLabel: DocumentReviewFormatting.formatTimestamp(thread.updatedAt, relativeTo: now),
                canNavigate: canNavigate,
                canReply: availability.isAvailable,
                canToggleResolution: availability.isAvailable,
                canReattach: canReattachOnSurface,
                canDelete: availability.isAvailable
            )

            entries.append(
                SortableEntry(
                    location: resolved?.navigableRange?.location ?? thread.anchor.utf16Range.location,
                    createdAt: thread.createdAt,
                    idString: thread.id.uuidString,
                    item: .sharedThread(item)
                )
            )
        }

        entries.sort { lhs, rhs in
            if lhs.location != rhs.location {
                return lhs.location < rhs.location
            }
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.idString < rhs.idString
        }

        return entries.map(\.item)
    }

    private func buildSharedAudienceNotice(
        store: AppStore,
        libraryID: UUID,
        loaded: LoadedDocument,
        anchorSurface: AnchorSurfaceKind?
    ) -> String? {
        if loaded.isTruncatedExcerpt {
            return "Annotations are unavailable for truncated preview excerpts."
        }
        if anchorSurface == nil {
            return "Switch to HTML Preview to anchor notes or comments to visible passages."
        }
        if store.mcpAccessStoreError != nil {
            return "Agent sharing settings are locked. Shared comments stay local until sharing is reset."
        }
        switch store.mcpAccessLevel(for: libraryID) {
        case .off:
            return "Library sharing is Off. Saved as shared feedback, visible to agents only if you share this library."
        case .readOnly:
            return "Visible to authorized agents with read-only access on this library."
        case .readWrite:
            return "Shared with authorized agents on this library (agents can read and reply)."
        }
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
        publishUpdatedOperationState()

        let session = sessionGeneration
        let taskID = operationID
        let task = Task { @MainActor [weak self] in
            defer {
                if let self {
                    self.actionTasks.removeValue(forKey: taskID)
                    if self.sessionGeneration == session, self.inFlightOperationIDs.remove(taskID) != nil {
                        self.publishUpdatedOperationState()
                    }
                }
            }
            await body()
        }
        actionTasks[taskID] = task
    }

    private func launchUnkeyedAction(
        body: @escaping @MainActor () async -> Void
    ) {
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                self?.actionTasks.removeValue(forKey: taskID)
            }
            await body()
        }
        actionTasks[taskID] = task
    }

    private func scheduleCoalescedRefresh(mode: RefreshMode) {
        activeRefreshTaskID &+= 1
        let taskID = activeRefreshTaskID
        activeRefreshTask?.cancel()
        activeRefreshTask = Task { @MainActor [weak self] in
            defer {
                if self?.activeRefreshTaskID == taskID {
                    self?.activeRefreshTask = nil
                }
            }
            guard !Task.isCancelled else { return }
            await self?.performRefresh(mode: mode)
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
        publishUpdatedOperationState()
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
        publishUpdatedOperationState()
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
        publishUpdatedOperationState()
    }

    private func clearVersionFailureIfPresent(documentKey: String) {
        if let failure = activeFailure,
           failure.scope == .version,
           failure.documentID == nil || failure.documentID == documentKey {
            activeFailure = nil
            publishUpdatedOperationState()
        }
    }

    private func makeOperationState() -> ReviewInspectorOperationState {
        ReviewInspectorOperationState(
            inFlightOperationIDs: inFlightOperationIDs,
            completedOperationIDs: completedOperationIDs,
            failure: activeFailure
        )
    }

    private func publishUpdatedOperationState() {
        state = ReviewInspectorState(
            document: state.document,
            currentSelection: state.currentSelection,
            selectedAnnotation: state.selectedAnnotation,
            isLoading: state.isLoading,
            operations: makeOperationState()
        )
    }

    private func clearSelectionInState() {
        guard state.currentSelection != nil else { return }
        state = ReviewInspectorState(
            document: state.document,
            currentSelection: nil,
            selectedAnnotation: state.selectedAnnotation,
            isLoading: state.isLoading,
            operations: state.operations
        )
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

    private func cancelAllTasks() {
        activeRefreshTaskID &+= 1
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        highlightSyncTask?.cancel()
        highlightSyncTask = nil
        for task in actionTasks.values {
            task.cancel()
        }
        actionTasks.removeAll()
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
