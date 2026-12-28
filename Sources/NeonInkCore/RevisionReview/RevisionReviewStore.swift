import Foundation

/// Bounded retention policy for deleted-document tombstones stored in `RevisionReview/state.json`.
///
/// Tombstones only need to outlive stale in-flight actions referencing a pre-delete revision
/// generation. Bounding them by age and count prevents `state.json` from growing without limit
/// across long-running workspaces while preserving active baselines, approvals, and revision
/// history intact.
struct DeletedTombstoneRetentionPolicy: Equatable, Hashable, Sendable {
    /// Maximum number of deleted-document tombstones retained across all libraries.
    let maxTombstoneCount: Int
    /// Optional maximum age (in seconds) for deleted-document tombstones; `nil` disables age expiry.
    let maxTombstoneAge: TimeInterval?

    static let `default` = DeletedTombstoneRetentionPolicy()

    init(
        maxTombstoneCount: Int = 1_000,
        maxTombstoneAge: TimeInterval? = 30 * 24 * 60 * 60
    ) {
        self.maxTombstoneCount = max(1, maxTombstoneCount)
        self.maxTombstoneAge = maxTombstoneAge.map { max(0, $0) }
    }
}

/// Durable, actor-isolated store for M4 review-baseline snapshots and human-only revision approval.
///
/// Storage is strictly isolated from user library folders, `state.json`, `ReviewInboxStore` (`Review/`),
/// `MCP/`, and any rebuildable search index database (`search.sqlite`). All files live under
/// `<stateDir>/RevisionReview/` derived from the app's `state.json` URL.
///
/// Key invariants:
/// - Review baselines pin the original version under review (captured on review start or comment
///   creation) and are never silently overwritten by subsequent reads, comments, or file revisions;
///   only an explicit `advanceBaseline` or `clearBaseline` changes the pinned baseline.
/// - Baseline snapshot disk budgets are enforced via deterministic oldest-captured-first (FIFO by
///   `capturedAt`, tie-broken by library ID then relative path) eviction so read-only queries never
///   mutate storage or shift eviction order.
/// - Approvals are human-only and bound to the exact `(DocumentID, revision, revisionGeneration)`.
///   Any later observed content change — including `A -> B -> A` reverts where `revisionGeneration`
///   increments — invalidates prior approval.
/// - Approval is strictly independent of read status, inbox reviewed status, thread resolution,
///   and agent inbox submission status.
public actor RevisionReviewStore {
    public nonisolated let stateURL: URL
    public nonisolated let storageDirectoryURL: URL
    public nonisolated let storeFileURL: URL
    public nonisolated let snapshotsDirectoryURL: URL
    public nonisolated let retentionPolicy: RevisionReviewRetentionPolicy

    private let tombstonePolicy: DeletedTombstoneRetentionPolicy
    private let storage: RevisionReviewStorageEngine
    private var state: PersistedRevisionReviewStore
    private var transaction: RevisionReviewStorageEngine.Transaction?
    private var version: RevisionReviewStorageEngine.Transaction.Version?

    /// Synchronous lifecycle operations may call other mutations. Only the outermost
    /// call acquires and releases the lock. Never suspend while holding it.
    private func beginMutation() throws -> Bool {
        guard transaction == nil else { return false }
        let writer = try storage.beginTransaction()
        do {
            // Skip re-decoding and scanning snapshots for every observation in a batch.
            let current = writer.version
            if current == nil || current != version {
                state = try storage.loadState(in: writer.directory)
                version = current
            }
            transaction = writer
            return true
        } catch {
            writer.finish()
            throw error
        }
    }

    private func endMutation(_ ownsLock: Bool) {
        guard ownsLock else { return }
        transaction?.finish()
        transaction = nil
    }

    /// Loads and reconciles persisted state away from the caller's actor.
    @concurrent
    public static func open(
        stateURL: URL,
        retentionPolicy: RevisionReviewRetentionPolicy = .default
    ) async throws -> RevisionReviewStore {
        try RevisionReviewStore(stateURL: stateURL, retentionPolicy: retentionPolicy)
    }

    /// Synchronous, read-only disk probe for root identity checks. Never runs orphan cleanup.
    public nonisolated func hasRecords(forLibraryID libraryID: UUID) throws -> Bool {
        try storage.hasRecords(forLibraryID: libraryID)
    }

    /// Initializes the store co-located beside the app's `state.json` URL.
    ///
    /// - Parameters:
    ///   - stateURL: The actual app `state.json` file URL (for example `PersistenceStore.fileURL`).
    ///   - retentionPolicy: Bounded disk retention policy for persisted baseline source snapshots.
    public init(
        stateURL: URL,
        retentionPolicy: RevisionReviewRetentionPolicy = .default
    ) throws {
        try self.init(
            stateURL: stateURL,
            retentionPolicy: retentionPolicy,
            tombstonePolicy: .default
        )
    }

    init(
        stateURL: URL,
        retentionPolicy: RevisionReviewRetentionPolicy = .default,
        tombstonePolicy: DeletedTombstoneRetentionPolicy
    ) throws {
        let engine = RevisionReviewStorageEngine(stateURL: stateURL)
        self.stateURL = engine.stateURL
        self.storageDirectoryURL = engine.storageDirectoryURL
        self.storeFileURL = engine.storeFileURL
        self.snapshotsDirectoryURL = engine.snapshotsDirectoryURL
        self.retentionPolicy = retentionPolicy
        self.tombstonePolicy = tombstonePolicy
        self.storage = engine
        let loaded = try engine.loadState()
        self.state = loaded.state
        self.version = loaded.version
    }

    // MARK: - Review Baseline Capture, Advance & Clear

    /// Pins a review baseline for `documentID` if none is currently set; otherwise preserves the
    /// existing original baseline untouched.
    ///
    /// Use this when the user starts reviewing a document or leaves a comment so subsequent edits
    /// (one or many) can still be compared against the original version under review.
    @discardableResult
    public func captureBaselineIfNeeded(
        documentID: DocumentID,
        expected: DocumentRevisionAuthority,
        current: DocumentRevisionAuthority,
        sourceText: String?,
        format: DocumentFormat? = nil,
        trigger: RevisionBaselineTrigger,
        at date: Date = Date()
    ) throws -> RevisionBaselineCaptureResult {
        let ownsLock = try beginMutation()
        defer { endMutation(ownsLock) }
        var nextState = state
        let libKey = nextState.libraryKey(for: documentID.libraryID)
        var record = nextState.libraries[libKey]?.documents[documentID.relativePath]
            ?? PersistedDocumentReviewRecord(documentID: documentID, format: format ?? documentID.format)

        if let rejection = validateRevisionAction(
            documentID: documentID,
            expected: expected,
            current: current,
            record: record
        ) {
            return .rejected(rejection)
        }

        let resolvedFormat = format ?? documentID.format
        record.format = PersistedDocumentFormat(format: resolvedFormat)

        if let existingBaseline = record.baseline {
            // Preserve the original version under review untouched. Still record a newer observed
            // authority if one arrived so stale actions cannot regress the store.
            let authorityAdvanced = record.lastObservedAuthority != current
            if authorityAdvanced {
                record.lastObservedAuthority = current
                var library = nextState.libraries[libKey] ?? PersistedLibraryReviewRecord(libraryID: documentID.libraryID)
                library.documents[documentID.relativePath] = record
                nextState.libraries[libKey] = library
                try commit(
                    nextState,
                    deletingSnapshots: [],
                    pruningTombstonesAt: date,
                    excludingKey: (libKey: libKey, relativePath: documentID.relativePath)
                )
            }
            return .keptExisting(verifiedBaselineMetadata(for: documentID, baseline: existingBaseline))
        }

        record.lastObservedAuthority = current
        let staged = try stageBaseline(
            authority: current,
            format: resolvedFormat,
            trigger: trigger,
            sourceText: sourceText,
            capturedAt: date,
            for: &record,
            in: &nextState,
            excludingKey: (libKey: libKey, relativePath: documentID.relativePath)
        )

        var updatedLibrary = nextState.libraries[libKey] ?? PersistedLibraryReviewRecord(libraryID: documentID.libraryID)
        updatedLibrary.documents[documentID.relativePath] = record
        nextState.libraries[libKey] = updatedLibrary

        do {
            try commit(
                nextState,
                deletingSnapshots: staged.filesToDeleteAfterCommit,
                pruningTombstonesAt: date,
                excludingKey: (libKey: libKey, relativePath: documentID.relativePath)
            )
        } catch {
            storage.deleteSnapshotFiles(staged.stagedFiles)
            throw error
        }

        return .captured(staged.baseline.metadata(for: documentID))
    }

    /// Convenience overload validating `ReviewDocumentState.presence == .present` and deriving
    /// `documentID`, `current`, and `format` directly from `state`.
    @discardableResult
    public func captureBaselineIfNeeded(
        for reviewState: ReviewDocumentState,
        expected: DocumentRevisionAuthority,
        sourceText: String?,
        trigger: RevisionBaselineTrigger,
        at date: Date = Date()
    ) throws -> RevisionBaselineCaptureResult {
        guard reviewState.presence == .present else {
            return .rejected(.documentUnavailable(documentID: reviewState.id, presence: reviewState.presence))
        }
        return try captureBaselineIfNeeded(
            documentID: reviewState.id,
            expected: expected,
            current: DocumentRevisionAuthority(reviewState: reviewState),
            sourceText: sourceText,
            format: reviewState.format,
            trigger: trigger,
            at: date
        )
    }

    /// Explicitly advances (or sets) the pinned review baseline to `current`.
    ///
    /// Never alters human approval state. Rejects stale or unavailable revisions.
    @discardableResult
    public func advanceBaseline(
        documentID: DocumentID,
        expected: DocumentRevisionAuthority,
        current: DocumentRevisionAuthority,
        sourceText: String?,
        format: DocumentFormat? = nil,
        at date: Date = Date()
    ) throws -> RevisionBaselineAdvanceResult {
        let ownsLock = try beginMutation()
        defer { endMutation(ownsLock) }
        var nextState = state
        let libKey = nextState.libraryKey(for: documentID.libraryID)
        var record = nextState.libraries[libKey]?.documents[documentID.relativePath]
            ?? PersistedDocumentReviewRecord(documentID: documentID, format: format ?? documentID.format)

        if let rejection = validateRevisionAction(
            documentID: documentID,
            expected: expected,
            current: current,
            record: record
        ) {
            return .rejected(rejection)
        }

        let resolvedFormat = format ?? documentID.format
        record.format = PersistedDocumentFormat(format: resolvedFormat)
        record.lastObservedAuthority = current

        let staged = try stageBaseline(
            authority: current,
            format: resolvedFormat,
            trigger: .explicitAdvance,
            sourceText: sourceText,
            capturedAt: date,
            for: &record,
            in: &nextState,
            excludingKey: (libKey: libKey, relativePath: documentID.relativePath)
        )

        var updatedLibrary = nextState.libraries[libKey] ?? PersistedLibraryReviewRecord(libraryID: documentID.libraryID)
        updatedLibrary.documents[documentID.relativePath] = record
        nextState.libraries[libKey] = updatedLibrary

        do {
            try commit(
                nextState,
                deletingSnapshots: staged.filesToDeleteAfterCommit,
                pruningTombstonesAt: date,
                excludingKey: (libKey: libKey, relativePath: documentID.relativePath)
            )
        } catch {
            storage.deleteSnapshotFiles(staged.stagedFiles)
            throw error
        }

        return .advanced(staged.baseline.metadata(for: documentID))
    }

    /// Convenience overload validating `ReviewDocumentState.presence == .present` and advancing
    /// the review baseline to `reviewState`'s current revision.
    @discardableResult
    public func advanceBaseline(
        for reviewState: ReviewDocumentState,
        expected: DocumentRevisionAuthority,
        sourceText: String?,
        at date: Date = Date()
    ) throws -> RevisionBaselineAdvanceResult {
        guard reviewState.presence == .present else {
            return .rejected(.documentUnavailable(documentID: reviewState.id, presence: reviewState.presence))
        }
        return try advanceBaseline(
            documentID: reviewState.id,
            expected: expected,
            current: DocumentRevisionAuthority(reviewState: reviewState),
            sourceText: sourceText,
            format: reviewState.format,
            at: date
        )
    }

    /// Clears the pinned review baseline and removes its persisted snapshot file while preserving
    /// approval state and observed authority history.
    public func clearBaseline(for documentID: DocumentID) throws {
        let ownsLock = try beginMutation()
        defer { endMutation(ownsLock) }
        var nextState = state
        let libKey = nextState.libraryKey(for: documentID.libraryID)
        guard var library = nextState.libraries[libKey],
              var record = library.documents[documentID.relativePath],
              let existing = record.baseline else {
            return
        }

        var filesToDelete: [String] = []
        if let snapshot = existing.snapshot {
            filesToDelete.append(snapshot.fileName)
        }
        record.baseline = nil
        library.documents[documentID.relativePath] = record
        nextState.libraries[libKey] = library

        try commit(nextState, deletingSnapshots: filesToDelete)
    }

    /// Independent stores publish by atomic replacement. A query must never
    /// report a cached approval after revocation or an unreadable replacement.
    private func refreshForRead() {
        guard transaction == nil else { return }
        if let version, version == storage.currentVersion { return }
        do {
            let loaded = try storage.loadState(mode: .refresh)
            state = loaded.state
            version = loaded.version
        } catch {
            // Nonthrowing queries fail closed. Retry on the next read or mutation.
            state = PersistedRevisionReviewStore()
            version = nil
        }
    }

    // MARK: - Baseline Queries & DocumentDiffEngine Comparison

    /// Returns whether `documentID` currently has a persisted review record (baseline, approval,
    /// observed authority, or deletion tombstone) in this store.
    public func hasTrackedRecord(for documentID: DocumentID) -> Bool {
        refreshForRead()
        let libKey = state.libraryKey(for: documentID.libraryID)
        return state.libraries[libKey]?.documents[documentID.relativePath] != nil
    }

    /// Returns metadata for the pinned review baseline of `documentID`, if one is set.
    ///
    /// Verifies the retained bytes on demand, including same-size edits made after launch.
    public func baseline(for documentID: DocumentID) -> RevisionBaselineMetadata? {
        refreshForRead()
        return cachedBaseline(for: documentID)
    }

    private func cachedBaseline(for documentID: DocumentID) -> RevisionBaselineMetadata? {
        let libKey = state.libraryKey(for: documentID.libraryID)
        guard let record = state.libraries[libKey]?.documents[documentID.relativePath],
              !record.isDeleted,
              let baseline = record.baseline else {
            return nil
        }
        return verifiedBaselineMetadata(for: documentID, baseline: baseline)
    }

    /// Reads and cryptographically verifies the retained baseline source text for `documentID`.
    /// Returns `nil` if no baseline is set, no snapshot was retained, or the snapshot file is
    /// missing or corrupted on disk.
    public func baselineSnapshot(for documentID: DocumentID) -> RevisionBaselineSnapshot? {
        refreshForRead()
        let libKey = state.libraryKey(for: documentID.libraryID)
        guard let record = state.libraries[libKey]?.documents[documentID.relativePath],
              !record.isDeleted,
              let baseline = record.baseline,
              let snapshot = baseline.snapshot else {
            return nil
        }

        switch readSnapshot(snapshot) {
        case .success(let verified):
            return RevisionBaselineSnapshot(
                metadata: baseline.metadata(for: documentID),
                text: verified,
                byteCount: snapshot.byteCount
            )
        case .failure:
            return nil
        }
    }

    /// Compares `currentSourceText` at `current` against the pinned review baseline for `documentID`
    /// using `DocumentDiffEngine` (supporting both Markdown and HTML).
    ///
    /// Rejects stale authorities and cleanly surfaces missing, evicted, oversized, or corrupted
    /// baseline snapshots without throwing or misattributing diff text.
    public func compareAgainstBaseline(
        documentID: DocumentID,
        current: DocumentRevisionAuthority,
        currentSourceText: String,
        format: DocumentFormat? = nil,
        limits: DocumentDiffLimits = .default
    ) -> RevisionBaselineComparison {
        refreshForRead()
        let libKey = state.libraryKey(for: documentID.libraryID)
        let record = state.libraries[libKey]?.documents[documentID.relativePath]
        let resolvedFormat = format ?? record?.format.resolved(fallback: documentID.format) ?? documentID.format

        if let record, record.isDeleted {
            return RevisionBaselineComparison(
                documentID: documentID,
                format: resolvedFormat,
                baseline: nil,
                current: current,
                baselineText: nil,
                currentText: currentSourceText,
                diff: nil,
                unavailableReason: .documentUnavailable(.deleted)
            )
        }

        if let observed = record?.lastObservedAuthority, isStale(current, relativeTo: observed) {
            return RevisionBaselineComparison(
                documentID: documentID,
                format: resolvedFormat,
                baseline: record?.baseline.map { verifiedBaselineMetadata(for: documentID, baseline: $0) },
                current: current,
                baselineText: nil,
                currentText: currentSourceText,
                diff: nil,
                unavailableReason: .staleAuthority(provided: current, lastObserved: observed)
            )
        }

        guard let baseline = record?.baseline else {
            return RevisionBaselineComparison(
                documentID: documentID,
                format: resolvedFormat,
                baseline: nil,
                current: current,
                baselineText: nil,
                currentText: currentSourceText,
                diff: nil,
                unavailableReason: .noBaselineSet
            )
        }

        let effectiveFormat = format ?? baseline.format.resolved(fallback: documentID.format)

        guard let snapshot = baseline.snapshot else {
            return RevisionBaselineComparison(
                documentID: documentID,
                format: effectiveFormat,
                baseline: baseline.metadata(for: documentID),
                current: current,
                baselineText: nil,
                currentText: currentSourceText,
                diff: nil,
                unavailableReason: baseline.snapshotUnavailableReason?.publicReason ?? .notCaptured
            )
        }

        switch readSnapshot(snapshot) {
        case .success(let verified):
            let diff = DocumentDiffEngine.diff(
                prior: verified,
                current: currentSourceText,
                format: effectiveFormat,
                limits: limits
            )
            return RevisionBaselineComparison(
                documentID: documentID,
                format: effectiveFormat,
                baseline: baseline.metadata(for: documentID),
                current: current,
                baselineText: verified,
                currentText: currentSourceText,
                diff: diff,
                unavailableReason: nil
            )

        case .failure(.missing):
            let updatedMetadata = baseline.metadata(
                for: documentID,
                overrideUnavailableReason: .missingFromStorage
            )
            return RevisionBaselineComparison(
                documentID: documentID,
                format: effectiveFormat,
                baseline: updatedMetadata,
                current: current,
                baselineText: nil,
                currentText: currentSourceText,
                diff: nil,
                unavailableReason: .missingFromStorage
            )

        case .failure(.corrupted):
            let updatedMetadata = baseline.metadata(
                for: documentID,
                overrideUnavailableReason: .corruptedSnapshot
            )
            return RevisionBaselineComparison(
                documentID: documentID,
                format: effectiveFormat,
                baseline: updatedMetadata,
                current: current,
                baselineText: nil,
                currentText: currentSourceText,
                diff: nil,
                unavailableReason: .corruptedSnapshot
            )
        }
    }

    /// Convenience overload deriving `documentID`, `current`, `format`, and presence validation
    /// directly from `reviewState`.
    public func compareAgainstBaseline(
        for reviewState: ReviewDocumentState,
        currentSourceText: String,
        limits: DocumentDiffLimits = .default
    ) -> RevisionBaselineComparison {
        let current = DocumentRevisionAuthority(reviewState: reviewState)
        guard reviewState.presence == .present else {
            return RevisionBaselineComparison(
                documentID: reviewState.id,
                format: reviewState.format,
                baseline: baseline(for: reviewState.id),
                current: current,
                baselineText: nil,
                currentText: currentSourceText,
                diff: nil,
                unavailableReason: .documentUnavailable(reviewState.presence)
            )
        }
        return compareAgainstBaseline(
            documentID: reviewState.id,
            current: current,
            currentSourceText: currentSourceText,
            format: reviewState.format,
            limits: limits
        )
    }

    // MARK: - Human-Only Approval & Revocation

    /// Records an explicit human approval for the exact still-current `(revision, revisionGeneration)`.
    ///
    /// Rejects stale revisions, stale authorities behind a previously observed generation, and
    /// unavailable/deleted documents. Never advances or clears the pinned review baseline.
    @discardableResult
    public func approveByHuman(
        documentID: DocumentID,
        expected: DocumentRevisionAuthority,
        current: DocumentRevisionAuthority,
        format: DocumentFormat? = nil,
        at date: Date = Date()
    ) throws -> RevisionApprovalActionResult {
        let ownsLock = try beginMutation()
        defer { endMutation(ownsLock) }
        var nextState = state
        let libKey = nextState.libraryKey(for: documentID.libraryID)
        var library = nextState.libraries[libKey] ?? PersistedLibraryReviewRecord(libraryID: documentID.libraryID)
        var record = library.documents[documentID.relativePath]
            ?? PersistedDocumentReviewRecord(documentID: documentID, format: format ?? documentID.format)

        if let rejection = validateRevisionAction(
            documentID: documentID,
            expected: expected,
            current: current,
            record: record
        ) {
            return .rejected(rejection)
        }

        record.format = PersistedDocumentFormat(format: format ?? documentID.format)
        record.lastObservedAuthority = current

        if let existing = record.approval, existing.authority == current {
            if state.libraries[libKey]?.documents[documentID.relativePath]?.lastObservedAuthority != current {
                library.documents[documentID.relativePath] = record
                nextState.libraries[libKey] = library
                try commit(
                    nextState,
                    deletingSnapshots: [],
                    pruningTombstonesAt: date,
                    excludingKey: (libKey: libKey, relativePath: documentID.relativePath)
                )
            }
            return .approved(existing.record(for: documentID))
        }

        let approval = PersistedDocumentApproval(
            authority: current,
            approvedBy: .human,
            approvedAt: date
        )
        record.approval = approval
        library.documents[documentID.relativePath] = record
        nextState.libraries[libKey] = library

        try commit(
            nextState,
            deletingSnapshots: [],
            pruningTombstonesAt: date,
            excludingKey: (libKey: libKey, relativePath: documentID.relativePath)
        )
        return .approved(approval.record(for: documentID))
    }

    /// Convenience overload validating `reviewState.presence == .present` and approving
    /// `reviewState`'s exact current `(currentRevision, revisionGeneration)` via human action.
    @discardableResult
    public func approveByHuman(
        for reviewState: ReviewDocumentState,
        expected: DocumentRevisionAuthority,
        at date: Date = Date()
    ) throws -> RevisionApprovalActionResult {
        guard reviewState.presence == .present else {
            return .rejected(.documentUnavailable(documentID: reviewState.id, presence: reviewState.presence))
        }
        return try approveByHuman(
            documentID: reviewState.id,
            expected: expected,
            current: DocumentRevisionAuthority(reviewState: reviewState),
            format: reviewState.format,
            at: date
        )
    }

    /// Explicitly revokes an active human approval for `current`.
    ///
    /// Rejects stale revisions/authorities and unavailable/deleted documents. Preserves the
    /// pinned review baseline untouched.
    @discardableResult
    public func revokeApprovalByHuman(
        documentID: DocumentID,
        expected: DocumentRevisionAuthority,
        current: DocumentRevisionAuthority,
        at date: Date = Date()
    ) throws -> RevisionApprovalRevocationResult {
        let ownsLock = try beginMutation()
        defer { endMutation(ownsLock) }
        var nextState = state
        let libKey = nextState.libraryKey(for: documentID.libraryID)
        var library = nextState.libraries[libKey] ?? PersistedLibraryReviewRecord(libraryID: documentID.libraryID)
        var record = library.documents[documentID.relativePath]
            ?? PersistedDocumentReviewRecord(documentID: documentID, format: documentID.format)

        if let rejection = validateRevisionAction(
            documentID: documentID,
            expected: expected,
            current: current,
            record: record
        ) {
            return .rejected(rejection)
        }

        let authorityAdvanced = record.lastObservedAuthority != current
        record.lastObservedAuthority = current

        guard let existing = record.approval, existing.authority == current else {
            if authorityAdvanced {
                library.documents[documentID.relativePath] = record
                nextState.libraries[libKey] = library
                try commit(
                    nextState,
                    deletingSnapshots: [],
                    pruningTombstonesAt: date,
                    excludingKey: (libKey: libKey, relativePath: documentID.relativePath)
                )
            }
            return .notCurrentlyApproved
        }

        record.approval = nil
        library.documents[documentID.relativePath] = record
        nextState.libraries[libKey] = library

        try commit(
            nextState,
            deletingSnapshots: [],
            pruningTombstonesAt: date,
            excludingKey: (libKey: libKey, relativePath: documentID.relativePath)
        )
        return .revoked(previousApproval: existing.record(for: documentID))
    }

    /// Convenience overload validating `reviewState.presence == .present` and revoking active
    /// human approval for `reviewState`'s exact current revision.
    @discardableResult
    public func revokeApprovalByHuman(
        for reviewState: ReviewDocumentState,
        expected: DocumentRevisionAuthority,
        at date: Date = Date()
    ) throws -> RevisionApprovalRevocationResult {
        guard reviewState.presence == .present else {
            return .rejected(.documentUnavailable(documentID: reviewState.id, presence: reviewState.presence))
        }
        return try revokeApprovalByHuman(
            documentID: reviewState.id,
            expected: expected,
            current: DocumentRevisionAuthority(reviewState: reviewState),
            at: date
        )
    }

    // MARK: - Explicit Approval & Combined Review Queries

    /// Evaluates whether `current` is currently approved by a human.
    ///
    /// Returns `.approved` strictly when:
    /// 1. The document is not deleted,
    /// 2. `current` is not stale relative to any newer authority previously observed by the store, and
    /// 3. An active human approval exists matching BOTH `current.revision` and `current.revisionGeneration`.
    ///
    /// Any later observed content change — including an `A -> B -> A` revert where
    /// `revisionGeneration` incremented — returns `.invalidatedByChange` (or `.staleAuthority`
    /// if queried with an outdated authority).
    public func currentApprovalStatus(
        for documentID: DocumentID,
        current: DocumentRevisionAuthority
    ) -> CurrentRevisionApprovalStatus {
        refreshForRead()
        return cachedApprovalStatus(for: documentID, current: current)
    }

    private func cachedApprovalStatus(
        for documentID: DocumentID,
        current: DocumentRevisionAuthority
    ) -> CurrentRevisionApprovalStatus {
        let libKey = state.libraryKey(for: documentID.libraryID)
        guard let record = state.libraries[libKey]?.documents[documentID.relativePath] else {
            return .notApproved
        }

        if record.isDeleted {
            return .documentUnavailable(.deleted)
        }

        if let observed = record.lastObservedAuthority, isStale(current, relativeTo: observed) {
            return .staleAuthority(provided: current, lastObserved: observed)
        }

        guard let approval = record.approval else {
            return .notApproved
        }

        if approval.authority == current {
            return .approved(approval.record(for: documentID))
        }
        return .invalidatedByChange(previousApproval: approval.record(for: documentID), current: current)
    }

    /// Evaluates current approval status from `ReviewDocumentState`.
    ///
    /// Deliberately ignores `isCurrentRevisionRead`, `isCurrentRevisionReviewed`,
    /// `isCurrentRevisionReviewRequested`, and `status` so approval remains strictly distinct
    /// from reading, inbox review, thread resolution, and agent review requests.
    public func currentApprovalStatus(
        for reviewState: ReviewDocumentState
    ) -> CurrentRevisionApprovalStatus {
        guard reviewState.presence == .present else {
            return .documentUnavailable(reviewState.presence)
        }
        return currentApprovalStatus(
            for: reviewState.id,
            current: DocumentRevisionAuthority(reviewState: reviewState)
        )
    }

    /// Convenience Boolean check equivalent to `currentApprovalStatus(for:current:).isApproved`.
    public func isRevisionApproved(
        documentID: DocumentID,
        current: DocumentRevisionAuthority
    ) -> Bool {
        currentApprovalStatus(for: documentID, current: current).isApproved
    }

    /// Convenience Boolean check equivalent to `currentApprovalStatus(for:).isApproved`.
    public func isRevisionApproved(for reviewState: ReviewDocumentState) -> Bool {
        currentApprovalStatus(for: reviewState).isApproved
    }

    /// Reconciliation needs the generation of deleted records, but never the
    /// retained text. Approval decisions still go through currentApprovalStatus.
    package struct ReconciliationMetadata: Sendable {
        package let isDeleted: Bool
        package let latestAuthority: DocumentRevisionAuthority?
        package var latestAuthorityApprovedAt: Date?
    }

    /// Used only to repair an Inbox baseline. Return the tracked revisions,
    /// without reading retained sources or walking the library inventory.
    package func reconciliationMetadata(in libraryID: UUID) -> [DocumentID: ReconciliationMetadata] {
        refreshForRead()
        let key = state.libraryKey(for: libraryID)
        guard let library = state.libraries[key] else { return [:] }
        var result: [DocumentID: ReconciliationMetadata] = [:]
        for record in library.documents.values {
            result[record.documentID] = reconciliationMetadata(record)
        }
        return result
    }

    package func reconciliationMetadata(for documentID: DocumentID) -> ReconciliationMetadata? {
        refreshForRead()
        let key = state.libraryKey(for: documentID.libraryID)
        guard let record = state.libraries[key]?.documents[documentID.relativePath] else { return nil }
        return reconciliationMetadata(record)
    }

    private func reconciliationMetadata(_ record: PersistedDocumentReviewRecord) -> ReconciliationMetadata {
        let authorities = [record.lastObservedAuthority, record.approval?.authority, record.baseline?.authority]
        let latest = authorities.compactMap { $0 }.max { $0.revisionGeneration < $1.revisionGeneration }
        return ReconciliationMetadata(
            isDeleted: record.isDeleted, latestAuthority: latest,
            latestAuthorityApprovedAt: record.approval?.authority == latest ? record.approval?.approvedAt : nil
        )
    }

    /// Returns a combined read-only view of the document's pinned baseline and current approval status.
    public func reviewSnapshot(
        for documentID: DocumentID,
        current: DocumentRevisionAuthority
    ) -> DocumentRevisionReviewSnapshot {
        refreshForRead()
        return DocumentRevisionReviewSnapshot(
            documentID: documentID,
            currentAuthority: current,
            baseline: cachedBaseline(for: documentID),
            approvalStatus: cachedApprovalStatus(for: documentID, current: current)
        )
    }

    /// Returns a combined read-only view of the document's pinned baseline and current approval status
    /// derived from `reviewState`.
    public func reviewSnapshot(for reviewState: ReviewDocumentState) -> DocumentRevisionReviewSnapshot {
        let current = DocumentRevisionAuthority(reviewState: reviewState)
        guard reviewState.presence == .present else {
            return DocumentRevisionReviewSnapshot(
                documentID: reviewState.id, currentAuthority: current, baseline: nil,
                approvalStatus: .documentUnavailable(reviewState.presence)
            )
        }
        return reviewSnapshot(for: reviewState.id, current: current)
    }

    /// Returns current bounded snapshot storage usage across all libraries.
    public func retentionUsage() -> RevisionReviewRetentionUsage {
        refreshForRead()
        var count = 0
        var totalBytes = 0
        for library in state.libraries.values {
            for doc in library.documents.values {
                if let snapshot = doc.baseline?.snapshot {
                    count += 1
                    totalBytes += snapshot.byteCount
                }
            }
        }
        return RevisionReviewRetentionUsage(
            snapshotCount: count,
            totalBytes: totalBytes,
            policy: retentionPolicy
        )
    }

    // MARK: - Observation, Rename, Deletion, Recreation & Cleanup Lifecycle

    /// Durably records an observed current `(revision, revisionGeneration)` for `documentID`.
    ///
    /// Advancing the observed authority invalidates any earlier approval (even across relaunch or
    /// subsequent stale queries) while leaving the pinned review baseline intact.
    @discardableResult
    public func observeRevision(
        documentID: DocumentID,
        current: DocumentRevisionAuthority,
        format: DocumentFormat? = nil,
        stagedAt: Date? = nil,
        at date: Date = Date()
    ) throws -> RevisionObservationResult {
        guard current.isValidRevision else {
            return .rejected(.invalidRevision(current.revision))
        }

        let ownsLock = try beginMutation()
        defer { endMutation(ownsLock) }
        var nextState = state
        let libKey = nextState.libraryKey(for: documentID.libraryID)
        var library = nextState.libraries[libKey] ?? PersistedLibraryReviewRecord(libraryID: documentID.libraryID)
        var record = library.documents[documentID.relativePath]
            ?? PersistedDocumentReviewRecord(documentID: documentID, format: format ?? documentID.format)

        if record.isDeleted {
            return .rejected(.documentUnavailable(documentID: documentID, presence: .deleted))
        }

        if let observed = record.lastObservedAuthority {
            // Recheck after the caller's lookup. A human may have approved a
            // newer publication while an older queued receipt was suspended.
            if let stagedAt, let approval = record.approval, approval.authority == observed, approval.approvedAt > stagedAt {
                return .unchanged(observed)
            }
            if isStale(current, relativeTo: observed) {
                return .rejected(
                    .staleAuthority(documentID: documentID, provided: current, lastObserved: observed)
                )
            }
            if observed == current {
                return .unchanged(current)
            }
        }

        record.format = PersistedDocumentFormat(format: format ?? documentID.format)
        record.lastObservedAuthority = current
        library.documents[documentID.relativePath] = record
        nextState.libraries[libKey] = library

        try commit(
            nextState,
            deletingSnapshots: [],
            pruningTombstonesAt: date,
            excludingKey: (libKey: libKey, relativePath: documentID.relativePath)
        )
        return .observed(current)
    }

    /// Synchronizes an observed `ReviewDocumentState` into this store:
    /// - `.present`: observes new revisions (and automatically recovers from a deleted tombstone
    ///   when the observed `revisionGeneration` is strictly newer).
    /// - `.deleted`: invalidates approval, clears baseline, and deletes retained snapshot files.
    /// - `.excluded` / `.disconnected`: preserves baseline and approval intact while unavailable.
    @discardableResult
    public func observeDocumentState(
        _ reviewState: ReviewDocumentState,
        at date: Date = Date()
    ) throws -> RevisionObservationResult {
        switch reviewState.presence {
        case .deleted:
            let id = reviewState.id
            let authority = DocumentRevisionAuthority(reviewState: reviewState)
            guard authority.isValidRevision else { return .rejected(.invalidRevision(authority.revision)) }
            return try markDeleted(id, authority: authority, stagedAt: nil, at: date)

        case .excluded, .disconnected:
            return .skippedUnavailable(reviewState.id, reviewState.presence)

        case .present:
            let authority = DocumentRevisionAuthority(reviewState: reviewState)
            guard authority.isValidRevision else {
                return .rejected(.invalidRevision(authority.revision))
            }

            let ownsLock = try beginMutation()
            defer { endMutation(ownsLock) }
            let libKey = state.libraryKey(for: reviewState.id.libraryID)
            if let existing = state.libraries[libKey]?.documents[reviewState.id.relativePath],
               existing.isDeleted {
                // Legacy .recreated submissions can predate this deletion.
                if let observed = existing.lastObservedAuthority,
                   authority.revisionGeneration <= observed.revisionGeneration {
                    return .rejected(
                        .staleAuthority(documentID: reviewState.id, provided: authority, lastObserved: observed)
                    )
                }
                return try handleDocumentRecreated(
                    reviewState.id,
                    authority: authority,
                    format: reviewState.format,
                    at: date
                )
            }

            return try observeRevision(
                documentID: reviewState.id,
                current: authority,
                format: reviewState.format,
                at: date
            )
        }
    }

    /// Migrates a document's pinned baseline, snapshot reference, approval, and observed authority
    /// across an unambiguous within-library rename.
    ///
    /// When `updatedAuthority` is provided (for example, rename + content change), the pinned
    /// baseline still carries over so the reviewer can diff against the original version, while
    /// advancing `lastObservedAuthority` automatically invalidates any approval bound to the
    /// prior revision.
    public func handleDocumentRenamed(
        from previousID: DocumentID,
        to newID: DocumentID,
        updatedAuthority: DocumentRevisionAuthority? = nil,
        format: DocumentFormat? = nil,
        at date: Date = Date()
    ) throws {
        let ownsLock = try beginMutation()
        defer { endMutation(ownsLock) }
        var authorities: [DocumentID: DocumentRevisionAuthority] = [:]
        if let updatedAuthority {
            authorities[newID] = updatedAuthority
        }
        try applyRenames([previousID: newID], updatedAuthorities: authorities, at: date)

        if let format {
            let persistedFormat = PersistedDocumentFormat(format: format)
            var nextState = state
            let libKey = nextState.libraryKey(for: newID.libraryID)
            if var library = nextState.libraries[libKey],
               var record = library.documents[newID.relativePath],
               record.format != persistedFormat {
                record.format = persistedFormat
                library.documents[newID.relativePath] = record
                nextState.libraries[libKey] = library
                try commit(
                    nextState,
                    deletingSnapshots: [],
                    pruningTombstonesAt: date,
                    excludingKey: (libKey: libKey, relativePath: newID.relativePath)
                )
            }
        }
    }

    /// Applies a batch of within-library document renames atomically, supporting two-file swaps
    /// (`A <-> B`) and multi-file chains (`A -> B`, `B -> C`) without clobbering baselines,
    /// approvals, or snapshot files.
    public func applyRenames(
        _ renames: [DocumentID: DocumentID],
        updatedAuthorities: [DocumentID: DocumentRevisionAuthority] = [:],
        operationID: UUID? = nil, stagedAt: Date? = nil,
        at date: Date = Date()
    ) throws {
        guard Set(renames.values).count == renames.count else {
            throw RevisionReviewStoreError.duplicateRenameDestination
        }
        var validRenames: [(from: DocumentID, to: DocumentID)] = []
        validRenames.reserveCapacity(renames.count)

        for (fromID, toID) in renames {
            guard fromID.libraryID == toID.libraryID else {
                throw RevisionReviewStoreError.crossLibraryRenameNotAllowed(from: fromID, to: toID)
            }
            if fromID != toID {
                validRenames.append((from: fromID, to: toID))
            }
        }

        guard !validRenames.isEmpty else { return }

        validRenames.sort { lhs, rhs in
            if lhs.from.libraryID.uuidString != rhs.from.libraryID.uuidString {
                return lhs.from.libraryID.uuidString < rhs.from.libraryID.uuidString
            }
            return lhs.from.relativePath < rhs.from.relativePath
        }

        let ownsLock = try beginMutation()
        defer { endMutation(ownsLock) }
        let previousFileNames = allReferencedSnapshotFileNames(in: state)
        var nextState = state

        // Group renames by library so swaps and chains stay strictly scoped to their library.
        var renamesByLibrary: [UUID: [(from: DocumentID, to: DocumentID)]] = [:]
        for pair in validRenames {
            renamesByLibrary[pair.from.libraryID, default: []].append(pair)
        }

        var stateChanged = false
        for (libraryID, pairs) in renamesByLibrary {
            let libKey = nextState.libraryKey(for: libraryID)
            if let operationID {
                guard nextState.completedRenames?[libKey] != operationID else { continue }
                if nextState.completedRenames == nil { nextState.completedRenames = [:] }
                nextState.completedRenames?[libKey] = operationID
                stateChanged = true
            }
            guard var library = nextState.libraries[libKey] else {
                continue
            }

            // Records established against the new catalog belong at their current
            // paths, including approvals on a reused source.
            let protected = library.documents.filter { $0.value.hasReview(after: stagedAt) }
            let originalDocs = library.documents.filter { protected[$0.key] == nil }
            let sourcePaths = Set(pairs.map(\.from.relativePath))
            let destinationPaths = Set(pairs.map(\.to.relativePath))

            // Vacate source paths that are not themselves targets of another rename in this batch.
            for oldPath in sourcePaths where !destinationPaths.contains(oldPath) {
                if library.documents.removeValue(forKey: oldPath) != nil {
                    stateChanged = true
                }
            }

            // Place migrated records at destination paths; if an untracked file moved onto a
            // previously tracked path, drop the overwritten destination record so stale state
            // is never inherited by the incoming file.
            for pair in pairs {
                let oldPath = pair.from.relativePath
                let newPath = pair.to.relativePath

                if var migrated = originalDocs[oldPath] {
                    migrated.documentID = pair.to
                    migrated.format = PersistedDocumentFormat(format: pair.to.format)
                    migrated.isDeleted = false
                    migrated.deletedAt = nil

                    if let updatedAuthority = updatedAuthorities[pair.to], updatedAuthority.isValidRevision {
                        if let observed = migrated.lastObservedAuthority {
                            if !isStale(updatedAuthority, relativeTo: observed) {
                                migrated.lastObservedAuthority = updatedAuthority
                            }
                        } else {
                            migrated.lastObservedAuthority = updatedAuthority
                        }
                    }

                    library.documents[newPath] = migrated
                    stateChanged = true
                } else if library.documents.removeValue(forKey: newPath) != nil {
                    stateChanged = true
                }
            }

            library.documents.merge(protected) { _, newer in newer }
            if library.documents.isEmpty {
                nextState.libraries.removeValue(forKey: libKey)
            } else {
                nextState.libraries[libKey] = library
            }
        }

        guard stateChanged else { return }

        let nextFileNames = allReferencedSnapshotFileNames(in: nextState)
        let filesToDelete = Array(previousFileNames.subtracting(nextFileNames))
        try commit(nextState, deletingSnapshots: filesToDelete, pruningTombstonesAt: date)
    }

    /// Marks `documentID` deleted: invalidates any active approval, clears its pinned review
    /// baseline, deletes any retained snapshot file, and preserves a lightweight tombstone with
    /// the last observed generation so stale pre-delete actions are rejected.
    ///
    /// Stale tombstones beyond `DeletedTombstoneRetentionPolicy` bounds are pruned automatically
    /// during the same atomic commit so `state.json` remains bounded.
    public func handleDocumentDeleted(
        _ documentID: DocumentID,
        stagedAt: Date? = nil, at date: Date = Date()
    ) throws {
        _ = try markDeleted(documentID, authority: nil, stagedAt: stagedAt, at: date)
    }

    private func markDeleted(
        _ documentID: DocumentID,
        authority: DocumentRevisionAuthority?,
        stagedAt: Date?, at date: Date
    ) throws -> RevisionObservationResult {
        let ownsLock = try beginMutation()
        defer { endMutation(ownsLock) }
        var nextState = state
        let libKey = nextState.libraryKey(for: documentID.libraryID)
        guard var library = nextState.libraries[libKey],
              var record = library.documents[documentID.relativePath],
              !record.hasReview(after: stagedAt) else {
            return .markedDeleted(documentID)
        }

        // The last edit may arrive only through deletion, even on an existing tombstone.
        // Keep its generation so a delayed present observation cannot revive the file.
        if let authority, let observed = record.lastObservedAuthority, isStale(authority, relativeTo: observed) {
            return .rejected(.staleAuthority(documentID: documentID, provided: authority, lastObserved: observed))
        }
        let latest = authority ?? record.lastObservedAuthority
        if record.isDeleted, record.baseline == nil, record.approval == nil, record.lastObservedAuthority == latest {
            return .markedDeleted(documentID)
        }

        var filesToDelete: [String] = []
        if let snapshot = record.baseline?.snapshot {
            filesToDelete.append(snapshot.fileName)
        }

        record.lastObservedAuthority = latest
        record.isDeleted = true
        record.deletedAt = date
        record.baseline = nil
        record.approval = nil

        library.documents[documentID.relativePath] = record
        nextState.libraries[libKey] = library

        try commit(
            nextState,
            deletingSnapshots: filesToDelete,
            pruningTombstonesAt: date,
            excludingKey: (libKey: libKey, relativePath: documentID.relativePath)
        )
        return .markedDeleted(documentID)
    }

    /// Handles recreation of a document at a previously tracked or deleted path.
    ///
    /// Clears any prior baseline (deleting its snapshot file), clears any prior approval so fresh
    /// human approval is always required, clears any deleted tombstone, and records `authority`
    /// as the newly observed revision.
    @discardableResult
    public func handleDocumentRecreated(
        _ documentID: DocumentID,
        authority: DocumentRevisionAuthority,
        format: DocumentFormat? = nil,
        stagedAt: Date? = nil, at date: Date = Date()
    ) throws -> RevisionObservationResult {
        guard authority.isValidRevision else {
            return .rejected(.invalidRevision(authority.revision))
        }

        let ownsLock = try beginMutation()
        defer { endMutation(ownsLock) }
        var nextState = state
        let libKey = nextState.libraryKey(for: documentID.libraryID)
        var library = nextState.libraries[libKey] ?? PersistedLibraryReviewRecord(libraryID: documentID.libraryID)

        if let existing = library.documents[documentID.relativePath], existing.hasReview(after: stagedAt) {
            return .unchanged(existing.lastObservedAuthority ?? authority)
        }
        var filesToDelete: [String] = []
        if let existing = library.documents[documentID.relativePath],
           let snapshot = existing.baseline?.snapshot {
            filesToDelete.append(snapshot.fileName)
        }

        let recreated = PersistedDocumentReviewRecord(
            documentID: documentID,
            format: format ?? documentID.format,
            lastObservedAuthority: authority,
            isDeleted: false,
            deletedAt: nil,
            baseline: nil,
            approval: nil
        )

        library.documents[documentID.relativePath] = recreated
        nextState.libraries[libKey] = library

        try commit(
            nextState,
            deletingSnapshots: filesToDelete,
            pruningTombstonesAt: date,
            excludingKey: (libKey: libKey, relativePath: documentID.relativePath)
        )
        return .observed(authority)
    }

    /// Completely removes all persisted baseline, approval, tombstone, and snapshot state for `documentID`.
    /// Never accesses or modifies files inside any user library directory.
    public func removeDocument(_ documentID: DocumentID) throws {
        let ownsLock = try beginMutation()
        defer { endMutation(ownsLock) }
        var nextState = state
        let libKey = nextState.libraryKey(for: documentID.libraryID)
        guard var library = nextState.libraries[libKey],
              let removed = library.documents.removeValue(forKey: documentID.relativePath) else {
            return
        }

        var filesToDelete: [String] = []
        if let snapshot = removed.baseline?.snapshot {
            filesToDelete.append(snapshot.fileName)
        }

        if library.documents.isEmpty {
            nextState.libraries.removeValue(forKey: libKey)
        } else {
            nextState.libraries[libKey] = library
        }

        try commit(nextState, deletingSnapshots: filesToDelete)
    }

    /// Removes all persisted baselines, approvals, tombstones, and baseline snapshot files for `libraryID`.
    /// Never accesses or modifies files inside any user library directory.
    public func removeLibrary(_ libraryID: UUID) throws {
        let ownsLock = try beginMutation()
        defer { endMutation(ownsLock) }
        var nextState = state
        let libKey = nextState.libraryKey(for: libraryID)
        let receipt = nextState.completedRenames?.removeValue(forKey: libKey)
        let removed = nextState.libraries.removeValue(forKey: libKey)
        guard removed != nil || receipt != nil else { return }

        var filesToDelete: [String] = []
        for doc in (removed?.documents ?? [:]).values {
            if let snapshot = doc.baseline?.snapshot {
                filesToDelete.append(snapshot.fileName)
            }
        }

        try commit(nextState, deletingSnapshots: filesToDelete)
    }

    /// Removes all persisted review state and snapshot files for libraries not in `allowedLibraryIDs`.
    /// Never accesses or modifies files inside any user library directory.
    @discardableResult
    public func pruneLibraries(keeping allowedLibraryIDs: Set<UUID>) throws -> Set<UUID> {
        let ownsLock = try beginMutation()
        defer { endMutation(ownsLock) }
        var nextState = state
        var filesToDelete: [String] = []
        var prunedIDs: Set<UUID> = []

        for (libKey, library) in state.libraries where !allowedLibraryIDs.contains(library.libraryID) {
            prunedIDs.insert(library.libraryID)
            nextState.libraries.removeValue(forKey: libKey)
            for doc in library.documents.values {
                if let snapshot = doc.baseline?.snapshot {
                    filesToDelete.append(snapshot.fileName)
                }
            }
        }

        nextState.completedRenames = state.completedRenames?.filter { key, _ in
            guard let id = UUID(uuidString: key) else { return false }
            return allowedLibraryIDs.contains(id)
        }
        guard !prunedIDs.isEmpty || state.completedRenames != nextState.completedRenames else {
            return []
        }

        try commit(nextState, deletingSnapshots: filesToDelete)
        return prunedIDs
    }

    // MARK: - Private Helpers

    private func validateRevisionAction(
        documentID: DocumentID,
        expected: DocumentRevisionAuthority,
        current: DocumentRevisionAuthority,
        record: PersistedDocumentReviewRecord
    ) -> RevisionReviewRejection? {
        guard expected.isValidRevision else {
            return .invalidRevision(expected.revision)
        }
        guard current.isValidRevision else {
            return .invalidRevision(current.revision)
        }
        if record.isDeleted {
            return .documentUnavailable(documentID: documentID, presence: .deleted)
        }
        guard expected == current else {
            return .staleRevision(documentID: documentID, expected: expected, current: current)
        }
        if let observed = record.lastObservedAuthority, isStale(current, relativeTo: observed) {
            return .staleAuthority(documentID: documentID, provided: current, lastObserved: observed)
        }
        return nil
    }

    private func isStale(
        _ candidate: DocumentRevisionAuthority,
        relativeTo observed: DocumentRevisionAuthority
    ) -> Bool {
        if candidate.revisionGeneration < observed.revisionGeneration {
            return true
        }
        if candidate.revisionGeneration == observed.revisionGeneration && candidate.revision != observed.revision {
            return true
        }
        return false
    }

    private struct StageBaselineOutcome {
        var baseline: PersistedReviewBaseline
        var stagedFiles: [String]
        var filesToDeleteAfterCommit: [String]
    }

    private func stageBaseline(
        authority: DocumentRevisionAuthority,
        format: DocumentFormat,
        trigger: RevisionBaselineTrigger,
        sourceText: String?,
        capturedAt: Date,
        for record: inout PersistedDocumentReviewRecord,
        in nextState: inout PersistedRevisionReviewStore,
        excludingKey: (libKey: String, relativePath: String)
    ) throws -> StageBaselineOutcome {
        var stagedFiles: [String] = []
        var filesToDelete: [String] = []

        filesToDelete.append(
            contentsOf: expireAgedSnapshots(in: &nextState, now: capturedAt, excludingKey: excludingKey)
        )

        if let oldSnapshot = record.baseline?.snapshot {
            filesToDelete.append(oldSnapshot.fileName)
        }

        guard let sourceText else {
            let baseline = PersistedReviewBaseline(
                authority: authority,
                format: format,
                trigger: trigger,
                capturedAt: capturedAt,
                snapshot: nil,
                snapshotUnavailableReason: .notCaptured
            )
            record.baseline = baseline
            return StageBaselineOutcome(
                baseline: baseline,
                stagedFiles: stagedFiles,
                filesToDeleteAfterCommit: filesToDelete
            )
        }

        let byteCount = sourceText.utf8.count

        // Per-document bound check.
        let limit = min(retentionPolicy.maxBytesPerDocument, RevisionReviewStorageEngine.maxSnapshotFileBytes)
        if byteCount > limit {
            let baseline = PersistedReviewBaseline(
                authority: authority,
                format: format,
                trigger: trigger,
                capturedAt: capturedAt,
                snapshot: nil,
                snapshotUnavailableReason: .exceedsPerDocumentLimit(
                    actualBytes: byteCount,
                    limitBytes: limit
                )
            )
            record.baseline = baseline
            return StageBaselineOutcome(
                baseline: baseline,
                stagedFiles: stagedFiles,
                filesToDeleteAfterCommit: filesToDelete
            )
        }

        // Global budget feasibility check (never evict other documents for an oversized snapshot).
        if retentionPolicy.maxSnapshotCount == 0 || byteCount > retentionPolicy.maxTotalBytes {
            let baseline = PersistedReviewBaseline(
                authority: authority,
                format: format,
                trigger: trigger,
                capturedAt: capturedAt,
                snapshot: nil,
                snapshotUnavailableReason: .exceedsTotalBudget(
                    actualBytes: byteCount,
                    budgetBytes: retentionPolicy.maxTotalBytes
                )
            )
            record.baseline = baseline
            return StageBaselineOutcome(
                baseline: baseline,
                stagedFiles: stagedFiles,
                filesToDeleteAfterCommit: filesToDelete
            )
        }

        // Stage snapshot file BEFORE committing state.json.
        let written = try storage.writeSnapshotText(sourceText)
        stagedFiles.append(written.fileName)

        let baseline = PersistedReviewBaseline(
            authority: authority,
            format: format,
            trigger: trigger,
            capturedAt: capturedAt,
            snapshot: PersistedBaselineSnapshot(
                fileName: written.fileName,
                byteCount: written.byteCount,
                contentSHA256: written.contentSHA256,
                capturedAt: capturedAt
            ),
            snapshotUnavailableReason: nil
        )
        record.baseline = baseline

        // Enforce aggregate byte and snapshot count budgets via deterministic oldest-captured-first
        // (FIFO by `capturedAt`, tie-broken by library key then relative path) eviction. Reading or
        // comparing a baseline stays read-only and does not change eviction order.
        let evicted = enforceGlobalRetentionBudgets(
            in: &nextState,
            incomingBytes: written.byteCount,
            excludingKey: excludingKey
        )
        filesToDelete.append(contentsOf: evicted)

        return StageBaselineOutcome(
            baseline: baseline,
            stagedFiles: stagedFiles,
            filesToDeleteAfterCommit: filesToDelete
        )
    }

    /// Enforces aggregate byte and snapshot count budgets using deterministic oldest-captured-first
    /// eviction (ordered by `capturedAt`, then library key, then relative path).
    private func enforceGlobalRetentionBudgets(
        in nextState: inout PersistedRevisionReviewStore,
        incomingBytes: Int,
        excludingKey: (libKey: String, relativePath: String)
    ) -> [String] {
        struct RetainedEntry {
            let libKey: String
            let relativePath: String
            let fileName: String
            let byteCount: Int
            let capturedAt: Date
        }

        var others: [RetainedEntry] = []
        var totalBytes = incomingBytes
        var totalCount = 1

        for (libKey, library) in nextState.libraries {
            for (relPath, doc) in library.documents {
                if libKey == excludingKey.libKey && relPath == excludingKey.relativePath {
                    continue
                }
                if let snapshot = doc.baseline?.snapshot {
                    totalBytes += snapshot.byteCount
                    totalCount += 1
                    others.append(
                        RetainedEntry(
                            libKey: libKey,
                            relativePath: relPath,
                            fileName: snapshot.fileName,
                            byteCount: snapshot.byteCount,
                            capturedAt: snapshot.capturedAt
                        )
                    )
                }
            }
        }

        guard totalBytes > retentionPolicy.maxTotalBytes || totalCount > retentionPolicy.maxSnapshotCount else {
            return []
        }

        others.sort { lhs, rhs in
            if lhs.capturedAt != rhs.capturedAt {
                return lhs.capturedAt < rhs.capturedAt
            }
            if lhs.libKey != rhs.libKey {
                return lhs.libKey < rhs.libKey
            }
            return lhs.relativePath < rhs.relativePath
        }

        var evictedFiles: [String] = []
        for entry in others {
            guard totalBytes > retentionPolicy.maxTotalBytes || totalCount > retentionPolicy.maxSnapshotCount else {
                break
            }
            if var library = nextState.libraries[entry.libKey],
               var doc = library.documents[entry.relativePath],
               var baseline = doc.baseline {
                baseline.snapshot = nil
                baseline.snapshotUnavailableReason = .evictedForBudget
                doc.baseline = baseline
                library.documents[entry.relativePath] = doc
                nextState.libraries[entry.libKey] = library
                evictedFiles.append(entry.fileName)
                totalBytes -= entry.byteCount
                totalCount -= 1
            }
        }
        return evictedFiles
    }

    private func expireAgedSnapshots(
        in nextState: inout PersistedRevisionReviewStore,
        now: Date,
        excludingKey: (libKey: String, relativePath: String)
    ) -> [String] {
        guard let maxAge = retentionPolicy.maxSnapshotAge else { return [] }
        var expiredFiles: [String] = []

        for (libKey, var library) in nextState.libraries {
            var modified = false
            for (relPath, var doc) in library.documents {
                if libKey == excludingKey.libKey && relPath == excludingKey.relativePath {
                    continue
                }
                if var baseline = doc.baseline,
                   let snapshot = baseline.snapshot,
                   now.timeIntervalSince(snapshot.capturedAt) > maxAge {
                    expiredFiles.append(snapshot.fileName)
                    baseline.snapshot = nil
                    baseline.snapshotUnavailableReason = .expired
                    doc.baseline = baseline
                    library.documents[relPath] = doc
                    modified = true
                }
            }
            if modified {
                nextState.libraries[libKey] = library
            }
        }

        return expiredFiles
    }

    private(set) var snapshotReadCount = 0

    private func readSnapshot(_ snapshot: PersistedBaselineSnapshot) -> Result<String, SnapshotReadFailure> {
        snapshotReadCount += 1
        return storage.readVerifiedSnapshotText(snapshot)
    }

    private func verifiedBaselineMetadata(
        for documentID: DocumentID,
        baseline: PersistedReviewBaseline
    ) -> RevisionBaselineMetadata {
        guard let snapshot = baseline.snapshot else {
            return baseline.metadata(for: documentID)
        }

        switch readSnapshot(snapshot) {
        case .success:
            return baseline.metadata(for: documentID)
        case .failure(.missing):
            return baseline.metadata(for: documentID, overrideUnavailableReason: .missingFromStorage)
        case .failure(.corrupted):
            return baseline.metadata(for: documentID, overrideUnavailableReason: .corruptedSnapshot)
        }
    }

    private func pruneStaleDeletedTombstones(
        in nextState: inout PersistedRevisionReviewStore,
        now: Date?,
        excludingKey: (libKey: String, relativePath: String)?
    ) {
        typealias Entry = (library: String, path: String, date: Date)
        var retained: [Entry] = []
        var expired: [Entry] = []
        var limit = tombstonePolicy.maxTombstoneCount
        for (key, library) in nextState.libraries {
            for (path, doc) in library.documents where doc.isDeleted && doc.baseline == nil && doc.approval == nil {
                // Keep the just-deleted record even if the clock moved backwards.
                if let excludingKey, key == excludingKey.libKey, path == excludingKey.relativePath {
                    limit = max(0, limit - 1)
                    continue
                }
                let entry: Entry = (key, path, doc.deletedAt ?? .distantPast)
                if let now, let age = tombstonePolicy.maxTombstoneAge,
                   let date = doc.deletedAt, now.timeIntervalSince(date) > age {
                    expired.append(entry)
                } else {
                    retained.append(entry)
                }
            }
        }
        if retained.count > limit {
            retained.sort { ($0.date, $0.library, $0.path) < ($1.date, $1.library, $1.path) }
            expired.append(contentsOf: retained.prefix(retained.count - limit))
        }
        for entry in expired {
            nextState.libraries[entry.library]?.documents.removeValue(forKey: entry.path)
            if nextState.libraries[entry.library]?.documents.isEmpty == true {
                nextState.libraries.removeValue(forKey: entry.library)
            }
        }
    }

    private func allReferencedSnapshotFileNames(in store: PersistedRevisionReviewStore) -> Set<String> {
        var names = Set<String>()
        for library in store.libraries.values {
            for doc in library.documents.values {
                if let fileName = doc.baseline?.snapshot?.fileName {
                    names.insert(fileName)
                }
            }
        }
        return names
    }

    private func commit(
        _ nextState: PersistedRevisionReviewStore,
        deletingSnapshots filesToDelete: [String],
        pruningTombstonesAt now: Date? = nil,
        excludingKey: (libKey: String, relativePath: String)? = nil
    ) throws {
        var stateToPersist = nextState
        pruneStaleDeletedTombstones(in: &stateToPersist, now: now, excludingKey: excludingKey)
        try storage.saveState(stateToPersist)
        self.state = stateToPersist
        version = transaction?.version
        if !filesToDelete.isEmpty {
            storage.deleteSnapshotFiles(filesToDelete)
        }
    }
}
