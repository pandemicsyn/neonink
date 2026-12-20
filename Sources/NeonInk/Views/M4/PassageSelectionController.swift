import Foundation
import NeonInkCore
import Observation

// MARK: - Internal Surface Adapter Protocol

@MainActor
protocol PassageSurfaceAdapter: AnyObject {
    var surfaceKind: PassageSurfaceKind { get }
    var currentDocumentIdentity: PassageDocumentIdentity? { get }

    func capturePassageSnapshot(expectedGeneration: UInt64) async -> Result<PassageDocumentSnapshot, PassageBridgeFailure>
    func captureVisibleDocumentText(expectedGeneration: UInt64) async -> Result<PassageVisibleTextSnapshot, PassageBridgeFailure>
    func applyHighlights(
        _ highlights: [PassageHighlight],
        expectedGeneration: UInt64
    ) async -> Result<PassageHighlightResult, PassageBridgeFailure>
    func jump(
        to range: NSRange,
        expectedGeneration: UInt64
    ) async -> Result<PassageNavigationResult, PassageBridgeFailure>
    func jumpToRenderedParagraph(
        _ target: PassageParagraphJumpTarget,
        expectedGeneration: UInt64
    ) async -> Result<PassageNavigationResult, PassageBridgeFailure>
    func clearSelection(expectedGeneration: UInt64) async
}

// MARK: - PassageSelectionController

/// Reusable `@MainActor` bridge controller coordinating native passage selection,
/// on-demand visible text & UTF-16 range retrieval, highlight rendering, and paragraph
/// navigation across both `SelectableReaderView` (`NSTextView`) and
/// `IsolatedHTMLPreviewView` (isolated `WKWebView`).
///
/// Designed for M4 integration without global notifications, polling, or full-document
/// extraction on every selection change.
@MainActor
@Observable
public final class PassageSelectionController {
    private static let transientJumpHighlightID = "__neonink.passage.transient-jump"

    private struct PendingParagraphJump {
        let target: PassageParagraphJumpTarget
        let expectedRevision: String?
        let expectedDocumentURL: URL?
    }

    // MARK: - Observable State

    public private(set) var status: PassageBridgeStatus = .detached
    public private(set) var activeSurface: PassageSurfaceKind?
    public private(set) var activeDocumentIdentity: PassageDocumentIdentity?
    public private(set) var documentGeneration: UInt64 = 0
    public private(set) var selectionSummary: PassageSelectionSummary = .empty()
    public private(set) var persistentHighlights: [PassageHighlight] = []
    public private(set) var transientHighlight: PassageHighlight?
    public private(set) var lastHighlightResult: PassageHighlightResult?
    public private(set) var lastNavigationResult: PassageNavigationResult?
    public private(set) var lastFailure: PassageBridgeFailure?

    public var activeHighlights: [PassageHighlight] {
        if let transientHighlight {
            return persistentHighlights + [transientHighlight]
        }
        return persistentHighlights
    }

    public var hasActionableSelection: Bool {
        selectionSummary.isActionable
    }

    public var isReady: Bool {
        switch status {
        case .ready, .degraded:
            return true
        case .detached, .preparing, .failed:
            return false
        }
    }

    // MARK: - Private Coordination State

    @ObservationIgnored private weak var activeAdapter: (any PassageSurfaceAdapter)?
    @ObservationIgnored private var eventHandlers: [UUID: @MainActor (PassageBridgeEvent) -> Void] = [:]
    @ObservationIgnored private var transientHighlightClearTask: Task<Void, Never>?
    @ObservationIgnored private var pendingParagraphJump: PendingParagraphJump?
    @ObservationIgnored private var pendingJumpTask: Task<Void, Never>?
    @ObservationIgnored private var highlightOperationToken: UInt64 = 0
    @ObservationIgnored private var navigationOperationToken: UInt64 = 0

    public init() {}

    isolated deinit {
        transientHighlightClearTask?.cancel()
        pendingJumpTask?.cancel()
    }

    // MARK: - Scoped Event Subscription

    /// Registers an observer for bridge lifecycle, selection, highlight, navigation, and failure events.
    @discardableResult
    public func addEventHandler(
        _ handler: @escaping @MainActor (PassageBridgeEvent) -> Void
    ) -> UUID {
        let id = UUID()
        eventHandlers[id] = handler
        return id
    }

    /// Removes a previously registered event observer.
    public func removeEventHandler(_ id: UUID) {
        eventHandlers.removeValue(forKey: id)
    }

    /// Signals that the user invoked a passage action (note, share, reattach, inspect) from a toolbar,
    /// menu, or keyboard shortcut while a selection is active or preserved across focus loss.
    @discardableResult
    public func requestSelectionAction(_ intent: PassageActionIntent) -> Bool {
        guard selectionSummary.isActionable else { return false }
        emit(.selectionActionRequested(intent: intent, summary: selectionSummary))
        return true
    }

    // MARK: - Unified Command Dispatch

    /// Executes a high-level `PassageCommand` against the active reader surface.
    public func perform(_ command: PassageCommand) async -> Result<PassageCommandResult, PassageBridgeFailure> {
        switch command {
        case .captureSelection(let intent):
            if selectionSummary.isActionable {
                emit(.selectionActionRequested(intent: intent, summary: selectionSummary))
            }
            return await capturePassageSnapshot().map { .snapshot($0) }

        case .captureVisibleText:
            return await captureVisibleDocumentText().map { .visibleText($0) }

        case .setHighlights(let highlights):
            return await setHighlights(highlights).map { .highlights($0) }

        case .clearHighlights:
            return await clearHighlights().map { .highlights($0) }

        case .highlightAndJump(let range, let role, let emphasize, let clearAfterSeconds):
            return await highlightAndJump(
                to: range,
                role: role,
                emphasize: emphasize,
                clearAfterSeconds: clearAfterSeconds
            ).map { .navigation($0) }

        case .jumpToRange(let range):
            return await jump(to: range).map { .navigation($0) }

        case .jumpToRenderedParagraph(let target):
            return await jumpToRenderedParagraph(target).map { .navigation($0) }

        case .clearSelection:
            await clearSelection()
            return .success(.selectionCleared)
        }
    }

    // MARK: - On-Demand Retrieval API

    /// Retrieves exact stable visible document text and exact UTF-16 selection range on demand
    /// (including selections preserved when SwiftUI controls take focus).
    public func capturePassageSnapshot() async -> Result<PassageDocumentSnapshot, PassageBridgeFailure> {
        switch ensureReadyAdapter() {
        case .failure(let failure):
            return .failure(failure)
        case .success(let (adapter, generation)):
            let result = await adapter.capturePassageSnapshot(expectedGeneration: generation)
            return validateAsyncResult(
                result,
                from: adapter,
                expectedGeneration: generation,
                payloadGeneration: { $0.documentGeneration }
            )
        }
    }

    /// Retrieves exact stable visible document text on demand without requiring a selection.
    public func captureVisibleDocumentText() async -> Result<PassageVisibleTextSnapshot, PassageBridgeFailure> {
        switch ensureReadyAdapter() {
        case .failure(let failure):
            return .failure(failure)
        case .success(let (adapter, generation)):
            let result = await adapter.captureVisibleDocumentText(expectedGeneration: generation)
            return validateAsyncResult(
                result,
                from: adapter,
                expectedGeneration: generation,
                payloadGeneration: { $0.documentGeneration }
            )
        }
    }

    // MARK: - Highlights & Navigation API

    /// Replaces persistent passage highlights (e.g., private notes, shared comments, reattach candidates)
    /// while preserving any active transient jump emphasis.
    public func setHighlights(
        _ highlights: [PassageHighlight]
    ) async -> Result<PassageHighlightResult, PassageBridgeFailure> {
        switch ensureReadyAdapter() {
        case .failure(let failure):
            return .failure(failure)
        case .success(let (adapter, generation)):
            persistentHighlights = highlights
            let opToken = nextHighlightOperationToken()
            let combined = activeHighlights
            let result = await adapter.applyHighlights(combined, expectedGeneration: generation)
            guard activeAdapter === adapter, documentGeneration == generation, isReady else {
                return .failure(.staleDocumentGeneration(expected: generation, current: documentGeneration))
            }
            guard opToken == highlightOperationToken else {
                if case .success = result {
                    await reconcileHighlights(on: adapter, generation: generation)
                }
                return .failure(.staleDocumentGeneration(expected: generation, current: documentGeneration))
            }
            let validated = validateAsyncResult(
                result,
                from: adapter,
                expectedGeneration: generation,
                payloadGeneration: { $0.documentGeneration }
            )
            if case .success(let highlightResult) = validated {
                handleAppliedHighlightResult(highlightResult, surface: adapter.surfaceKind, generation: generation)
            }
            return validated
        }
    }

    /// Clears all persistent and transient highlights on the active reader surface.
    public func clearHighlights() async -> Result<PassageHighlightResult, PassageBridgeFailure> {
        transientHighlightClearTask?.cancel()
        transientHighlightClearTask = nil
        transientHighlight = nil
        persistentHighlights = []
        let opToken = nextHighlightOperationToken()

        switch ensureReadyAdapter() {
        case .failure(let failure):
            return .failure(failure)
        case .success(let (adapter, generation)):
            let result = await adapter.applyHighlights([], expectedGeneration: generation)
            guard activeAdapter === adapter, documentGeneration == generation, isReady else {
                return .failure(.staleDocumentGeneration(expected: generation, current: documentGeneration))
            }
            guard opToken == highlightOperationToken else {
                if case .success = result {
                    await reconcileHighlights(on: adapter, generation: generation)
                }
                return .failure(.staleDocumentGeneration(expected: generation, current: documentGeneration))
            }
            let validated = validateAsyncResult(
                result,
                from: adapter,
                expectedGeneration: generation,
                payloadGeneration: { $0.documentGeneration }
            )
            if case .success(let highlightResult) = validated {
                handleAppliedHighlightResult(highlightResult, surface: adapter.surfaceKind, generation: generation)
            }
            return validated
        }
    }

    /// Highlights a resolved UTF-16 range and scrolls the active reader directly to it.
    public func highlightAndJump(
        to range: NSRange,
        role: PassageHighlightRole = .jumpTarget,
        emphasize: Bool = true,
        clearAfterSeconds: TimeInterval? = nil
    ) async -> Result<PassageNavigationResult, PassageBridgeFailure> {
        guard range.location != NSNotFound, range.location >= 0, range.length >= 0 else {
            let failure = PassageBridgeFailure.rangeOutOfBounds(requested: range, documentUTF16Length: 0)
            recordFailure(failure)
            return .failure(failure)
        }

        switch ensureReadyAdapter() {
        case .failure(let failure):
            return .failure(failure)
        case .success(let (adapter, generation)):
            let navToken = nextNavigationOperationToken()
            let navResult = await adapter.jump(to: range, expectedGeneration: generation)
            guard activeAdapter === adapter,
                  documentGeneration == generation,
                  isReady,
                  navToken == navigationOperationToken else {
                return .failure(.staleDocumentGeneration(expected: generation, current: documentGeneration))
            }

            let validatedNav = validateAsyncResult(
                navResult,
                from: adapter,
                expectedGeneration: generation,
                payloadGeneration: { $0.documentGeneration }
            )
            let nav: PassageNavigationResult
            switch validatedNav {
            case .success(let resolved):
                nav = resolved
            case .failure(let failure):
                return .failure(failure)
            }

            var highlightMode = nav.highlightMode
            if range.length > 0 && nav.resolvedRange.length > 0 {
                let highlight = PassageHighlight(
                    id: Self.transientJumpHighlightID,
                    utf16Range: nav.resolvedRange,
                    role: role,
                    isEmphasized: emphasize
                )
                let hlResult = await applyTransientHighlight(
                    highlight,
                    clearAfterSeconds: clearAfterSeconds,
                    adapter: adapter,
                    generation: generation,
                    navigationToken: navToken
                )
                switch hlResult {
                case .success(let applied):
                    highlightMode = applied.mode
                case .failure(let failure):
                    return .failure(failure)
                }
            }

            guard activeAdapter === adapter,
                  documentGeneration == generation,
                  isReady,
                  navToken == navigationOperationToken else {
                return .failure(.staleDocumentGeneration(expected: generation, current: documentGeneration))
            }

            let combined = PassageNavigationResult(
                documentGeneration: nav.documentGeneration,
                surface: nav.surface,
                resolvedRange: nav.resolvedRange,
                didScroll: nav.didScroll,
                highlightMode: highlightMode,
                resolutionStrategy: nav.resolutionStrategy
            )
            lastNavigationResult = combined
            emit(.navigationCompleted(combined))
            return .success(combined)
        }
    }

    /// Scrolls the active reader surface to a resolved UTF-16 range without modifying highlights.
    public func jump(to range: NSRange) async -> Result<PassageNavigationResult, PassageBridgeFailure> {
        switch ensureReadyAdapter() {
        case .failure(let failure):
            return .failure(failure)
        case .success(let (adapter, generation)):
            let navToken = nextNavigationOperationToken()
            let result = await adapter.jump(to: range, expectedGeneration: generation)
            guard activeAdapter === adapter,
                  documentGeneration == generation,
                  isReady,
                  navToken == navigationOperationToken else {
                return .failure(.staleDocumentGeneration(expected: generation, current: documentGeneration))
            }
            let validated = validateAsyncResult(
                result,
                from: adapter,
                expectedGeneration: generation,
                payloadGeneration: { $0.documentGeneration }
            )
            if case .success(let nav) = validated {
                lastNavigationResult = nav
                emit(.navigationCompleted(nav))
            }
            return validated
        }
    }

    /// Jumps to the rendered paragraph corresponding to an edited Markdown source position or snippet.
    public func jumpToRenderedParagraph(
        _ target: PassageParagraphJumpTarget
    ) async -> Result<PassageNavigationResult, PassageBridgeFailure> {
        switch ensureReadyAdapter() {
        case .failure(let failure):
            return .failure(failure)
        case .success(let (adapter, generation)):
            let navToken = nextNavigationOperationToken()
            let result = await adapter.jumpToRenderedParagraph(target, expectedGeneration: generation)
            guard activeAdapter === adapter,
                  documentGeneration == generation,
                  isReady,
                  navToken == navigationOperationToken else {
                return .failure(.staleDocumentGeneration(expected: generation, current: documentGeneration))
            }
            let validated = validateAsyncResult(
                result,
                from: adapter,
                expectedGeneration: generation,
                payloadGeneration: { $0.documentGeneration }
            )
            switch validated {
            case .success(let nav):
                var highlightMode = nav.highlightMode
                if let role = target.highlightRole, nav.resolvedRange.length > 0 {
                    let highlight = PassageHighlight(
                        id: Self.transientJumpHighlightID,
                        utf16Range: nav.resolvedRange,
                        role: role,
                        isEmphasized: true
                    )
                    let hlResult = await applyTransientHighlight(
                        highlight,
                        clearAfterSeconds: target.clearHighlightAfterSeconds,
                        adapter: adapter,
                        generation: generation,
                        navigationToken: navToken
                    )
                    switch hlResult {
                    case .success(let applied):
                        highlightMode = applied.mode
                    case .failure(.staleDocumentGeneration(let expected, let current)):
                        return .failure(.staleDocumentGeneration(expected: expected, current: current))
                    case .failure:
                        break
                    }
                }
                guard activeAdapter === adapter,
                      documentGeneration == generation,
                      isReady,
                      navToken == navigationOperationToken else {
                    return .failure(.staleDocumentGeneration(expected: generation, current: documentGeneration))
                }
                let finalNav = PassageNavigationResult(
                    documentGeneration: nav.documentGeneration,
                    surface: nav.surface,
                    resolvedRange: nav.resolvedRange,
                    didScroll: nav.didScroll,
                    highlightMode: highlightMode,
                    resolutionStrategy: nav.resolutionStrategy
                )
                lastNavigationResult = finalNav
                emit(.navigationCompleted(finalNav))
                return .success(finalNav)
            case .failure(let failure):
                return .failure(failure)
            }
        }
    }

    /// Schedules a post-edit jump to run automatically as soon as the rendered Markdown surface
    /// becomes ready (optionally scoped to an expected revision or URL).
    public func scheduleJumpToRenderedParagraph(
        _ target: PassageParagraphJumpTarget,
        expectedRevision: String? = nil,
        expectedDocumentURL: URL? = nil
    ) {
        pendingJumpTask?.cancel()
        pendingJumpTask = nil
        pendingParagraphJump = PendingParagraphJump(
            target: target,
            expectedRevision: expectedRevision,
            expectedDocumentURL: expectedDocumentURL?.standardizedFileURL
        )
        attemptPendingParagraphJumpIfReady()
    }

    /// Cancels any scheduled post-edit paragraph jump.
    public func cancelPendingParagraphJump() {
        pendingJumpTask?.cancel()
        pendingJumpTask = nil
        pendingParagraphJump = nil
    }

    /// Clears the current live and preserved selection on the active surface.
    public func clearSelection() async {
        guard let adapter = activeAdapter else {
            resetSelectionOnly(generation: documentGeneration)
            return
        }
        let generation = documentGeneration
        await adapter.clearSelection(expectedGeneration: generation)
        guard activeAdapter === adapter, documentGeneration == generation else { return }
        resetSelectionOnly(generation: generation)
    }

    /// Manually resets controller state and increments `documentGeneration`, rejecting any in-flight callbacks.
    public func reset(reason: PassageResetReason = .manualReset) {
        if reason == .manualReset {
            cancelPendingParagraphJump()
        }
        advanceGenerationAndClearState(
            reason: reason,
            nextSurface: activeSurface,
            nextIdentity: nil,
            nextStatus: activeAdapter == nil ? .detached : .preparing(surface: activeAdapter!.surfaceKind)
        )
    }

    // MARK: - Internal Adapter Lifecycle API

    @discardableResult
    func attachAdapter(
        _ adapter: any PassageSurfaceAdapter,
        identity: PassageDocumentIdentity? = nil,
        isReady: Bool = false
    ) -> UInt64 {
        let isSwitchingAdapter = (activeAdapter !== adapter)
        let reason: PassageResetReason = isSwitchingAdapter ? .surfaceChanged : .documentReplaced
        if let identity, let pending = pendingParagraphJump,
           shouldCancelPendingJump(pending, forIncomingIdentity: identity) {
            cancelPendingParagraphJump()
        }
        activeAdapter = adapter
        let generation = advanceGenerationAndClearState(
            reason: reason,
            nextSurface: adapter.surfaceKind,
            nextIdentity: identity,
            nextStatus: isReady
                ? .ready(surface: adapter.surfaceKind, documentGeneration: documentGeneration &+ 1)
                : .preparing(surface: adapter.surfaceKind)
        )
        if isReady {
            status = .ready(surface: adapter.surfaceKind, documentGeneration: generation)
            emit(
                .surfaceReady(
                    surface: adapter.surfaceKind,
                    documentGeneration: generation,
                    documentURL: identity?.documentURL,
                    contentRevision: identity?.contentRevision
                )
            )
            attemptPendingParagraphJumpIfReady()
        }
        return generation
    }

    func detachAdapter(_ adapter: any PassageSurfaceAdapter) {
        guard activeAdapter === adapter else { return }
        activeAdapter = nil
        advanceGenerationAndClearState(
            reason: .surfaceDetached,
            nextSurface: nil,
            nextIdentity: nil,
            nextStatus: .detached
        )
    }

    @discardableResult
    func beginDocumentReplacement(
        from adapter: any PassageSurfaceAdapter,
        identity: PassageDocumentIdentity
    ) -> UInt64 {
        guard activeAdapter === adapter else { return 0 }
        // Keep a scheduled post-edit paragraph jump ONLY if it matches this incoming document revision/URL.
        if let pending = pendingParagraphJump,
           shouldCancelPendingJump(pending, forIncomingIdentity: identity) {
            cancelPendingParagraphJump()
        }

        return advanceGenerationAndClearState(
            reason: .documentReplaced,
            nextSurface: adapter.surfaceKind,
            nextIdentity: identity,
            nextStatus: .preparing(surface: adapter.surfaceKind)
        )
    }

    func adapterDidBecomeReady(
        _ adapter: any PassageSurfaceAdapter,
        generation: UInt64,
        identity: PassageDocumentIdentity
    ) {
        guard activeAdapter === adapter, generation == documentGeneration else { return }
        if let pending = pendingParagraphJump,
           shouldCancelPendingJump(pending, forIncomingIdentity: identity) {
            cancelPendingParagraphJump()
        }
        activeSurface = adapter.surfaceKind
        activeDocumentIdentity = identity
        lastFailure = nil
        status = .ready(surface: adapter.surfaceKind, documentGeneration: generation)
        emit(
            .surfaceReady(
                surface: adapter.surfaceKind,
                documentGeneration: generation,
                documentURL: identity.documentURL,
                contentRevision: identity.contentRevision
            )
        )
        attemptPendingParagraphJumpIfReady()
    }

    func adapterDidUpdateSelection(
        _ adapter: any PassageSurfaceAdapter,
        generation: UInt64,
        utf16Range: NSRange?,
        previewText: String,
        source: PassageSelectionSource
    ) {
        guard activeAdapter === adapter, generation == documentGeneration, isReady else { return }

        let boundedPreview = Self.truncateUTF16(previewText, limit: PassageSelectionSummary.maxPreviewUTF16Length)
        let summary = PassageSelectionSummary(
            surface: adapter.surfaceKind,
            documentGeneration: generation,
            documentURL: activeDocumentIdentity?.documentURL,
            contentRevision: activeDocumentIdentity?.contentRevision,
            hasSelection: source != .none,
            utf16Range: utf16Range,
            previewText: boundedPreview,
            source: source
        )
        guard summary != selectionSummary else { return }
        selectionSummary = summary
        if summary.hasSelection {
            emit(.selectionChanged(summary))
        } else {
            emit(.selectionCleared(documentGeneration: generation))
        }
    }

    func adapterDidClearSelection(
        _ adapter: any PassageSurfaceAdapter,
        generation: UInt64
    ) {
        guard activeAdapter === adapter, generation == documentGeneration else { return }
        resetSelectionOnly(generation: generation)
    }

    func adapterDidReportFailure(
        _ adapter: any PassageSurfaceAdapter,
        generation: UInt64,
        failure: PassageBridgeFailure,
        resetSelection: Bool = true
    ) {
        guard activeAdapter === adapter, generation == documentGeneration else { return }
        if resetSelection {
            transientHighlightClearTask?.cancel()
            transientHighlightClearTask = nil
            transientHighlight = nil
            persistentHighlights = []
            highlightOperationToken &+= 1
            navigationOperationToken &+= 1
            selectionSummary = .empty(
                surface: adapter.surfaceKind,
                documentGeneration: generation,
                documentURL: activeDocumentIdentity?.documentURL,
                contentRevision: activeDocumentIdentity?.contentRevision
            )
        }
        status = .failed(failure)
        recordFailure(failure)
    }

    func adapterDidReportDegraded(
        _ adapter: any PassageSurfaceAdapter,
        generation: UInt64,
        message: String
    ) {
        guard activeAdapter === adapter, generation == documentGeneration else { return }
        status = .degraded(surface: adapter.surfaceKind, documentGeneration: generation, message: message)
        emit(.bridgeDegraded(surface: adapter.surfaceKind, message: message))
    }

    // MARK: - Private Helpers

    private func ensureReadyAdapter() -> Result<(any PassageSurfaceAdapter, UInt64), PassageBridgeFailure> {
        guard let adapter = activeAdapter else {
            let failure = PassageBridgeFailure.noActiveSurface
            recordFailure(failure)
            return .failure(failure)
        }
        switch status {
        case .ready(_, let gen), .degraded(_, let gen, _):
            guard gen == documentGeneration else {
                let failure = PassageBridgeFailure.staleDocumentGeneration(expected: gen, current: documentGeneration)
                return .failure(failure)
            }
            return .success((adapter, documentGeneration))
        case .preparing(let surface):
            let failure = PassageBridgeFailure.surfaceNotReady(
                surface: surface,
                reason: "The document is still loading. Try again once rendering finishes."
            )
            recordFailure(failure)
            return .failure(failure)
        case .failed(let existingFailure):
            recordFailure(existingFailure)
            return .failure(existingFailure)
        case .detached:
            let failure = PassageBridgeFailure.noActiveSurface
            recordFailure(failure)
            return .failure(failure)
        }
    }

    private func nextHighlightOperationToken() -> UInt64 {
        highlightOperationToken &+= 1
        return highlightOperationToken
    }

    private func nextNavigationOperationToken() -> UInt64 {
        navigationOperationToken &+= 1
        return navigationOperationToken
    }

    private func validateAsyncResult<T>(
        _ result: Result<T, PassageBridgeFailure>,
        from adapter: any PassageSurfaceAdapter,
        expectedGeneration: UInt64,
        payloadGeneration: ((T) -> UInt64)? = nil
    ) -> Result<T, PassageBridgeFailure> {
        guard activeAdapter === adapter, documentGeneration == expectedGeneration else {
            // Late callback from a replaced document or detached surface: reject without mutating state.
            return .failure(
                .staleDocumentGeneration(expected: expectedGeneration, current: documentGeneration)
            )
        }
        switch result {
        case .success(let value):
            if let payloadGeneration, payloadGeneration(value) != expectedGeneration {
                return .failure(
                    .staleDocumentGeneration(expected: expectedGeneration, current: documentGeneration)
                )
            }
            return .success(value)
        case .failure(let failure):
            if case .staleDocumentGeneration = failure {
                return .failure(failure)
            }
            recordFailure(failure)
            return .failure(failure)
        }
    }

    private func applyTransientHighlight(
        _ highlight: PassageHighlight,
        clearAfterSeconds: TimeInterval?,
        adapter: any PassageSurfaceAdapter,
        generation: UInt64,
        navigationToken: UInt64
    ) async -> Result<PassageHighlightResult, PassageBridgeFailure> {
        let hlToken = nextHighlightOperationToken()
        let combined = persistentHighlights + [highlight]
        let hlResult = await adapter.applyHighlights(combined, expectedGeneration: generation)

        guard activeAdapter === adapter,
              documentGeneration == generation,
              isReady else {
            return .failure(.staleDocumentGeneration(expected: generation, current: documentGeneration))
        }

        guard hlToken == highlightOperationToken,
              navigationToken == navigationOperationToken else {
            if case .success = hlResult {
                await reconcileHighlights(on: adapter, generation: generation)
            }
            return .failure(.staleDocumentGeneration(expected: generation, current: documentGeneration))
        }

        let validated = validateAsyncResult(
            hlResult,
            from: adapter,
            expectedGeneration: generation,
            payloadGeneration: { $0.documentGeneration }
        )
        switch validated {
        case .success(let applied):
            if applied.appliedCount > 0 {
                transientHighlight = highlight
                handleAppliedHighlightResult(applied, surface: adapter.surfaceKind, generation: generation)
                scheduleTransientHighlightClearIfNeeded(
                    after: clearAfterSeconds,
                    generation: generation,
                    adapter: adapter,
                    highlightToken: hlToken
                )
            } else {
                // Skipped highlight (e.g., out of bounds) must never leave a transient highlight active.
                transientHighlightClearTask?.cancel()
                transientHighlightClearTask = nil
                transientHighlight = nil
                handleAppliedHighlightResult(applied, surface: adapter.surfaceKind, generation: generation)
            }
            return .success(applied)
        case .failure(let failure):
            return .failure(failure)
        }
    }

    private func reconcileHighlights(
        on adapter: any PassageSurfaceAdapter,
        generation: UInt64
    ) async {
        guard activeAdapter === adapter,
              documentGeneration == generation,
              isReady else {
            return
        }
        let reconcileToken = highlightOperationToken
        let authoritative = activeHighlights
        let result = await adapter.applyHighlights(authoritative, expectedGeneration: generation)
        guard activeAdapter === adapter,
              documentGeneration == generation,
              isReady,
              reconcileToken == highlightOperationToken else {
            return
        }
        if case .success(let applied) = result, applied.documentGeneration == generation {
            handleAppliedHighlightResult(applied, surface: adapter.surfaceKind, generation: generation)
        }
    }

    @discardableResult
    private func advanceGenerationAndClearState(
        reason: PassageResetReason,
        nextSurface: PassageSurfaceKind?,
        nextIdentity: PassageDocumentIdentity?,
        nextStatus: PassageBridgeStatus
    ) -> UInt64 {
        transientHighlightClearTask?.cancel()
        transientHighlightClearTask = nil
        documentGeneration &+= 1
        highlightOperationToken &+= 1
        navigationOperationToken &+= 1
        let generation = documentGeneration
        activeSurface = nextSurface
        activeDocumentIdentity = nextIdentity
        persistentHighlights = []
        transientHighlight = nil
        lastHighlightResult = nil
        lastNavigationResult = nil
        if case .failed(let failure) = nextStatus {
            lastFailure = failure
        } else {
            lastFailure = nil
        }
        selectionSummary = .empty(
            surface: nextSurface,
            documentGeneration: generation,
            documentURL: nextIdentity?.documentURL,
            contentRevision: nextIdentity?.contentRevision
        )
        status = nextStatus
        emit(.surfaceReset(documentGeneration: generation, reason: reason))
        return generation
    }

    private func resetSelectionOnly(generation: UInt64) {
        let empty = PassageSelectionSummary.empty(
            surface: activeSurface,
            documentGeneration: generation,
            documentURL: activeDocumentIdentity?.documentURL,
            contentRevision: activeDocumentIdentity?.contentRevision
        )
        guard selectionSummary != empty else { return }
        selectionSummary = empty
        emit(.selectionCleared(documentGeneration: generation))
    }

    private func handleAppliedHighlightResult(
        _ result: PassageHighlightResult,
        surface: PassageSurfaceKind,
        generation: UInt64
    ) {
        lastHighlightResult = result
        if case .degradedScrollOnly(let reason) = result.mode {
            status = .degraded(surface: surface, documentGeneration: generation, message: reason)
            emit(.bridgeDegraded(surface: surface, message: reason))
        }
        emit(.highlightsApplied(result))
    }

    private func scheduleTransientHighlightClearIfNeeded(
        after duration: TimeInterval?,
        generation: UInt64,
        adapter: any PassageSurfaceAdapter,
        highlightToken: UInt64
    ) {
        transientHighlightClearTask?.cancel()
        transientHighlightClearTask = nil
        guard let duration, duration > 0 else { return }

        let nanoseconds = UInt64(min(duration, 60) * 1_000_000_000)
        transientHighlightClearTask = Task { @MainActor [weak self, weak adapter] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled,
                  let self,
                  let adapter,
                  self.activeAdapter === adapter,
                  self.documentGeneration == generation,
                  self.isReady,
                  self.highlightOperationToken == highlightToken,
                  self.transientHighlight != nil else {
                return
            }
            self.transientHighlight = nil
            let clearToken = self.nextHighlightOperationToken()
            let result = await adapter.applyHighlights(self.activeHighlights, expectedGeneration: generation)
            guard self.activeAdapter === adapter,
                  self.documentGeneration == generation,
                  self.isReady else {
                return
            }
            guard clearToken == self.highlightOperationToken else {
                if case .success = result {
                    await self.reconcileHighlights(on: adapter, generation: generation)
                }
                return
            }
            if case .success(let applied) = self.validateAsyncResult(
                result,
                from: adapter,
                expectedGeneration: generation,
                payloadGeneration: { $0.documentGeneration }
            ) {
                self.handleAppliedHighlightResult(applied, surface: adapter.surfaceKind, generation: generation)
            }
        }
    }

    private func shouldCancelPendingJump(
        _ pending: PendingParagraphJump,
        forIncomingIdentity identity: PassageDocumentIdentity
    ) -> Bool {
        let revisionMismatch = pending.expectedRevision != nil
            && identity.contentRevision != nil
            && pending.expectedRevision != identity.contentRevision
        let urlMismatch = pending.expectedDocumentURL != nil
            && identity.documentURL != nil
            && pending.expectedDocumentURL?.standardizedFileURL != identity.documentURL?.standardizedFileURL
        return revisionMismatch || urlMismatch
    }

    private func pendingJumpMatches(
        _ pending: PendingParagraphJump,
        identity: PassageDocumentIdentity?
    ) -> Bool {
        if let expectedRev = pending.expectedRevision {
            guard identity?.contentRevision == expectedRev else {
                return false
            }
        }
        if let expectedURL = pending.expectedDocumentURL {
            guard let currentURL = identity?.documentURL,
                  currentURL.standardizedFileURL == expectedURL.standardizedFileURL else {
                return false
            }
        }
        return true
    }

    private func attemptPendingParagraphJumpIfReady() {
        guard let pending = pendingParagraphJump,
              let adapter = activeAdapter,
              adapter.surfaceKind == .renderedMarkdown,
              isReady else {
            return
        }

        guard pendingJumpMatches(pending, identity: activeDocumentIdentity) else {
            return
        }

        let target = pending.target
        let generation = documentGeneration
        pendingParagraphJump = nil
        pendingJumpTask?.cancel()
        pendingJumpTask = Task { @MainActor [weak self] in
            guard let self, self.documentGeneration == generation else { return }
            _ = await self.jumpToRenderedParagraph(target)
        }
    }

    private func recordFailure(_ failure: PassageBridgeFailure) {
        lastFailure = failure
        emit(.bridgeFailed(failure))
    }

    private func emit(_ event: PassageBridgeEvent) {
        let handlers = Array(eventHandlers.values)
        for handler in handlers {
            handler(event)
        }
    }

    private static func truncateUTF16(_ text: String, limit: Int) -> String {
        let ns = text as NSString
        guard ns.length > limit else { return text }
        let safeRange = UTF16TextUtilities.safeRange(NSRange(location: 0, length: limit), in: ns)
        return ns.substring(with: safeRange)
    }
}
