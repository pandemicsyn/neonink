import Darwin
import Foundation
import NeonInkCore
import Observation

/// Coordinates one Markdown editing session.
///
/// Session guarantees:
/// - Keeps all bounded disk reads, `SourceTextCodec` decode/encode work, SHA-256 hashing,
///   draft persistence, and `HumanMarkdownSaveService.save` off `MainActor`.
/// - Debounces and sequences draft writes to `EditorDraftStore`, guaranteeing a full flush
///   on document switch, close, return to reader, and app quit.
/// - Preserves exact bytes (UTF-8 BOM, CRLF/LF/CR/mixed endings, trailing newline, untouched lines),
///   concurrent user edits made during asynchronous saving, and both versions on disk conflict.
/// - Rechecks registered libraries in persisted state. Standalone files are restricted to
///   their captured root identity and exact path. Neither requires an MCP grant.
@MainActor
@Observable
public final class MarkdownEditorSession {
    public static let defaultDraftDebounceNanoseconds: UInt64 = 300_000_000 // 300 ms
    public static let defaultMaxEditableBytes: Int = DocumentLoader.defaultMaxRenderBytes

    private static let pausedDraftWarning = "Recovery paused. Your latest edits are only in this window. Save or copy them before closing."

    // MARK: - Observable State

    /// Currently open Markdown document identifier, or `nil` when no document is open.
    public private(set) var documentID: DocumentID?

    /// Whether an editable Markdown document is currently loaded in the session.
    public var isOpen: Bool {
        documentID != nil
    }

    /// LF-normalized Markdown source text.
    public private(set) var text = ""

    package enum BufferChange { case edit, replacement }

    /// Includes programmatic replacements such as draft recovery and disk reloads.
    @ObservationIgnored package var onBufferChange: (@MainActor (BufferChange) -> Void)?

    /// Drafts snapshot the current UTF-16 selection only when content needs persistence.
    public private(set) var selection = EditorSelection()

    /// Save lifecycle state.
    public private(set) var saveState: EditorSaveState = .clean

    /// Recoverable draft banner state.
    public private(set) var draftRecovery: EditorDraftRecoveryState?

    /// Active side-by-side disk conflict context.
    public private(set) var conflict: EditorConflictState?

    /// Optional dismissible status message (reload notice, draft failure, rejection reason).
    public private(set) var statusMessage: String?

    /// Monotonic revision incremented when `EditorTextViewBridge` should reset its undo stack.
    public private(set) var undoResetRevision: Int = 0

    /// Whether the active editor surface accepts edits.
    public private(set) var isEditable: Bool = false

    /// Exact UTF-8 dirty state relative to the current editing base.
    public private(set) var hasUnsavedChanges: Bool = false

    /// SHA-256 hex digest of the editing base currently tracked by the session.
    public private(set) var baseRevision: String?

    /// SHA-256 hex digest of the latest on-disk revision being compared in conflict review.
    public private(set) var comparedDiskRevision: String?

    /// Source encoding profile of the active document's base bytes.
    public private(set) var encodingProfile: SourceEncodingProfile?

    /// Latest draft persistence failure message, cleared once a subsequent draft write succeeds.
    public private(set) var lastDraftPersistenceError: String?

    public var hasRecoverableDraft: Bool {
        draftRecovery != nil
    }

    package var recoverableDraftBaseRevision: String? {
        guard case .valid(let draft, _, _, _) = pendingRecoverableDraft else { return nil }
        return draft.baseRevision
    }

    public var hasActiveConflict: Bool {
        conflict != nil
    }

    /// True when the app should await `prepareForQuit()` before terminating.
    public var needsFlushBeforeQuit: Bool {
        needsDraftPersistence
            || draftQueue.hasWork
            || pendingAutosave != nil
            || activeSaveTask != nil
            || activeRenameTask != nil
    }

    // MARK: - Integration Callbacks (AppStore Hooks)

    /// Invoked on `MainActor` after a human save commits atomically to disk.
    @ObservationIgnored public var onSaveCompleted: (@MainActor (MarkdownEditorSaveCompletion) -> Void)?

    /// Invoked on `MainActor` after flushing pending draft state when returning to the rendered reader.
    @ObservationIgnored public var onReturnToReader: (@MainActor (MarkdownEditorReturnToReaderRequest) -> Void)?

    package var documentTitle: String? {
        guard let activeDocument else { return nil }
        return activeDocument.heading ?? Self.fallbackTitle(for: activeDocument.documentID)
    }

    // MARK: - Private Internal Models

    private struct ActiveDocumentContext {
        var documentID: DocumentID
        var library: LibraryRecord
        let heading: String?
        let renameHintOnOpen: DocumentID?
        var baseRawData: Data
        var baseRevision: String
        var baseEditorText: String
        var encodingProfile: SourceEncodingProfile
        var baseFilesystemIdentity: FilesystemIdentity?
        var relocatedFrom: DocumentID?
        var draftCreatedAt: Date?
        var followedMove: UUID?

        mutating func rebase(onto snapshot: DiskDocumentSnapshot) {
            baseRawData = snapshot.rawData
            baseRevision = snapshot.revision
            baseEditorText = snapshot.editorText
            encodingProfile = snapshot.encodingProfile
            baseFilesystemIdentity = snapshot.filesystemIdentity
        }
    }

    private enum PendingRecoverableDraft {
        case valid(
            draft: EditorDraft,
            sourceDocumentID: DocumentID,
            relocatedFrom: DocumentID?,
            diskRelation: EditorDraftDiskRelation
        )
        case invalid(
            sourceDocumentID: DocumentID
        )

        var sourceDocumentID: DocumentID {
            switch self {
            case .valid(_, let sourceID, _, _):
                return sourceID
            case .invalid(let sourceID):
                return sourceID
            }
        }
    }

    private enum DraftQueueAction: Sendable {
        case save(
            draft: EditorDraft,
            generation: UInt64,
            draftSequence: UInt64,
            requiresPriorDraftCheck: Bool
        )
        case discard(
            documentID: DocumentID,
            upToVersion: UInt64,
            generation: UInt64
        )
    }

    private enum OutgoingDraftFlushResult {
        case flushed
        case failed
        case superseded(flushed: Bool)
    }

    private enum DraftStorageHealth: Equatable, Sendable {
        case accessible
        case missing
        case blocked(String)
    }

    private actor DraftStorageInspector {
        func inspect(draftsDirectoryURL: URL) -> DraftStorageHealth {
            var st = stat()
            if lstat(draftsDirectoryURL.path, &st) == 0 {
                guard (st.st_mode & S_IFMT) == S_IFDIR else {
                    return .blocked("recovery storage path is not a safe directory")
                }
                if Darwin.access(draftsDirectoryURL.path, R_OK | X_OK) != 0 {
                    return .blocked(MarkdownEditorFormatting.posixMessage(errno))
                }
                return .accessible
            }

            let err = errno
            if err == ENOENT {
                let parentURL = draftsDirectoryURL.deletingLastPathComponent()
                var parentStat = stat()
                if lstat(parentURL.path, &parentStat) == 0 {
                    if (parentStat.st_mode & S_IFMT) != S_IFDIR {
                        return .blocked("recovery storage parent path is not a directory")
                    }
                    if Darwin.access(parentURL.path, R_OK | X_OK) != 0 {
                        return .blocked(MarkdownEditorFormatting.posixMessage(errno))
                    }
                } else {
                    let parentErr = errno
                    if parentErr != ENOENT {
                        return .blocked(MarkdownEditorFormatting.posixMessage(parentErr))
                    }
                }
                return .missing
            }

            return .blocked(MarkdownEditorFormatting.posixMessage(err))
        }
    }

    private struct InFlightSaveSnapshot {
        let saveID: UInt64
        let generation: UInt64
        let documentID: DocumentID
        let savedEditorText: String
        var preSaveDraftVersion: UInt64?
    }

    // MARK: - Dependencies & Non-Observed Coordination State

    @ObservationIgnored public let stateURL: URL
    @ObservationIgnored public let draftStore: EditorDraftStore

    @ObservationIgnored private let diskIO: MarkdownEditorDiskIO
    @ObservationIgnored private let draftStorageInspector = DraftStorageInspector()
    @ObservationIgnored private let draftDebounceNanoseconds: UInt64
    @ObservationIgnored private let maxEditableBytes: Int
    @ObservationIgnored private let saveAction: MarkdownEditorSaveAction
    @ObservationIgnored private let nowProvider: @Sendable () -> Date

    @ObservationIgnored private var activeDocument: ActiveDocumentContext?
    @ObservationIgnored private var comparedDiskState: DiskDocumentSnapshot?
    @ObservationIgnored private var pendingRecoverableDraft: PendingRecoverableDraft?

    @ObservationIgnored private var isDiskFileMissing = false
    @ObservationIgnored package private(set) var sessionGeneration: UInt64 = 0
    @ObservationIgnored private var openTransitionToken: UInt64 = 0
    @ObservationIgnored private var externalRefreshToken: UInt64 = 0
    @ObservationIgnored package private(set) var localEditSequence: UInt64 = 0
    @ObservationIgnored private let draftQueue = DraftPersistenceQueue()
    @ObservationIgnored private var activeStatusBannerIsDraftError = false
    @ObservationIgnored private var requiresPriorDraftCheckBeforePersist = false
    @ObservationIgnored private var ownedPreCollisionSourceDraft: (documentID: DocumentID, version: UInt64)?

    @ObservationIgnored private var activeSaveID: UInt64 = 0
    @ObservationIgnored private var autosaveDelay: Duration?
    // Recovery restores the buffer but doesn't authorize a write if the
    // original disk revision comes back after a conflict or an outage.
    @ObservationIgnored private var hasEditedSinceOpenOrRecovery = false
    @ObservationIgnored private var pendingAutosave: Task<Void, Never>?
    /// A local rename starts before the file monitor observes the path change.
    /// Keep accepting edits and persisting recovery drafts while it completes.
    @ObservationIgnored package var pendingFileMove: Task<Void, Never>?
    @ObservationIgnored private var firstPendingEdit: ContinuousClock.Instant?
    package var savesAutomatically: Bool { autosaveDelay != nil }
    package var hasPendingAutosave: Bool { savesAutomatically && (pendingAutosave != nil || activeSaveTask != nil) }
    @ObservationIgnored private var activeSaveTask: Task<MarkdownEditorSaveOutcome, Never>?
    @ObservationIgnored private var inFlightSaveSnapshot: InFlightSaveSnapshot?
    @ObservationIgnored private var uneditedSaveDraftVersions: [UInt64: UInt64] = [:]

    // The session may follow a file even when the durable draft move failed.
    @ObservationIgnored package private(set) var committedDraftRenameID: UUID?
    @ObservationIgnored private var activeRenameID: UInt64 = 0
    @ObservationIgnored private var activeRenameTask: Task<Bool, Never>?
    @ObservationIgnored var beforeDraftRenameForTesting: (@MainActor () async -> Void)?
    @ObservationIgnored var beforeSaveWaitForTesting: (@MainActor () -> Void)?
    @ObservationIgnored private var isApplyingExternalRename = false

    // MARK: - Initialization

    public convenience init(
        stateURL: URL,
        draftStore: EditorDraftStore
    ) {
        self.init(
            stateURL: stateURL,
            draftStore: draftStore,
            draftDebounceNanoseconds: Self.defaultDraftDebounceNanoseconds,
            maxEditableBytes: Self.defaultMaxEditableBytes,
            saveAction: MarkdownEditorDiskIO.defaultSaveAction,
            nowProvider: { Date() }
        )
    }

    package convenience init(stateURL: URL, draftStore: EditorDraftStore, scope: LibraryRecord, file: DocumentID) {
        self.init(stateURL: stateURL, singleFile: (scope, file), draftStore: draftStore)
    }

    init(
        stateURL: URL,
        singleFile: (LibraryRecord, DocumentID)? = nil,
        draftStore: EditorDraftStore,
        draftDebounceNanoseconds: UInt64 = MarkdownEditorSession.defaultDraftDebounceNanoseconds,
        maxEditableBytes: Int = MarkdownEditorSession.defaultMaxEditableBytes,
        saveAction: @escaping MarkdownEditorSaveAction = MarkdownEditorDiskIO.defaultSaveAction,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        let standardizedStateURL = stateURL.standardizedFileURL
        self.stateURL = standardizedStateURL
        self.draftStore = draftStore
        self.diskIO = MarkdownEditorDiskIO(stateURL: standardizedStateURL, singleFile: singleFile)
        self.draftDebounceNanoseconds = draftDebounceNanoseconds
        self.maxEditableBytes = max(1_024, maxEditableBytes)
        self.saveAction = saveAction
        self.nowProvider = nowProvider
    }

    // MARK: - Opening & Closing Documents

    /// Opens a Markdown `LoadedDocument` belonging to `library`, reading exact raw bytes off `MainActor`
    /// and checking `EditorDraftStore` for any recoverable or renamed draft.
    /// Rejects HTML, truncated excerpts, fallback/error documents, invalid UTF-8, symlinks, and oversized files.
    @discardableResult
    public func open(
        document: LoadedDocument,
        in library: LibraryRecord,
        initialSelection: EditorSelection? = nil,
        renamedFrom: DocumentID? = nil
    ) async -> MarkdownEditorOpenResult {
        openTransitionToken &+= 1
        let myOpenToken = openTransitionToken
        await waitForInFlightRename()
        guard openTransitionToken == myOpenToken else {
            return .superseded
        }
        let initialGeneration = sessionGeneration

        // Flush any outgoing dirty draft BEFORE resetting active state so a draft-store
        // failure never silently drops in-memory edits, while avoiding a bogus v2 draft
        // when an in-flight save already covers the exact current text.
        switch await flushOutgoingDraftIfNeeded(
            expectedTransitionToken: myOpenToken,
            expectedGeneration: initialGeneration
        ) {
        case .superseded:
            return .superseded
        case .failed:
            let message = lastDraftPersistenceError
                ?? "Could not save a recovery copy before switching documents. Your current edits were kept safely."
            showDraftError(message)
            return .rejected(.outgoingDraftNotPersisted(message))
        case .flushed:
            break
        }

        let myGeneration = advanceGenerationAndResetActiveState(clearStatusMessage: true)

        if let rejection = validateLoadedDocument(document, in: library) {
            statusMessage = rejection.userFacingMessage
            activeStatusBannerIsDraftError = false
            return .rejected(rejection)
        }

        let diskResult = await diskIO.readRegularMarkdownFile(
            relativePath: document.id.relativePath,
            in: library,
            maxBytes: maxEditableBytes
        )
        guard sessionGeneration == myGeneration else {
            return .superseded
        }

        let snapshot: DiskDocumentSnapshot
        switch diskResult {
        case .success(let loaded):
            snapshot = loaded
        case .failure(let rejection):
            statusMessage = rejection.userFacingMessage
            activeStatusBannerIsDraftError = false
            return .rejected(rejection)
        }

        let storageHealth = await draftStorageInspector.inspect(
            draftsDirectoryURL: draftStore.draftsDirectoryURL
        )
        let renamedFrom = renamedFrom?.libraryID == library.id ? renamedFrom : nil
        let (restoreOutcome, invalidRecordSourceID, nextVersion) = await draftStore.editorRestoreOutcome(
            for: document.id, revision: snapshot.revision, identity: snapshot.filesystemIdentity,
            renamedFrom: renamedFrom, library: library
        )

        guard sessionGeneration == myGeneration else {
            return .superseded
        }

        let heading = document.outline.first(where: { $0.level == 1 })?.title
        let context = ActiveDocumentContext(
            documentID: document.id,
            library: library,
            heading: heading?.isEmpty == false ? heading : nil,
            renameHintOnOpen: renamedFrom,
            baseRawData: snapshot.rawData,
            baseRevision: snapshot.revision,
            baseEditorText: snapshot.editorText,
            encodingProfile: snapshot.encodingProfile,
            baseFilesystemIdentity: snapshot.filesystemIdentity,
            relocatedFrom: nil,
            draftCreatedAt: nil
        )

        activeDocument = context
        documentID = document.id
        baseRevision = snapshot.revision
        comparedDiskRevision = nil
        comparedDiskState = nil
        encodingProfile = snapshot.encodingProfile
        isDiskFileMissing = false
        hasUnsavedChanges = false
        localEditSequence = 0
        hasEditedSinceOpenOrRecovery = false
        draftQueue.resetDocument(assignedVersion: nextVersion > 0 ? nextVersion - 1 : 0)
        lastDraftPersistenceError = nil
        activeStatusBannerIsDraftError = false
        if case .blocked = storageHealth {
            requiresPriorDraftCheckBeforePersist = true
        } else {
            requiresPriorDraftCheckBeforePersist = false
        }
        statusMessage = nil
        conflict = nil
        saveState = .clean

        let safeSelection = Self.clampSelection(initialSelection ?? EditorSelection(), in: snapshot.editorText)
        applyProgrammaticTextAndSelection(
            text: snapshot.editorText,
            selection: safeSelection,
            resetUndo: true
        )

        let hasRecoverable = applyRestoreOutcome(
            restoreOutcome,
            storageHealth: storageHealth,
            invalidRecordSourceID: invalidRecordSourceID
        )
        isEditable = (pendingRecoverableDraft == nil)

        return .opened(
            documentID: document.id,
            revision: snapshot.revision,
            hasRecoverableDraft: hasRecoverable
        )
    }

    /// Flushes any pending debounced or queued draft write for the active document.
    /// Returns `true` when no draft write was needed or all queued writes persisted cleanly.
    @discardableResult
    public func flushDraft() async -> Bool {
        if isApplyingExternalRename {
            await waitForInFlightRename()
        }
        let initialGeneration = sessionGeneration
        draftQueue.cancelDebounce()

        while shouldEnqueueOutgoingDraft || draftQueue.hasWork {
            let sequenceBeforeDrain = draftQueue.sequence
            if shouldEnqueueOutgoingDraft {
                enqueueCurrentDraftSave()
            } else {
                draftQueue.cancelDebounce()
            }

            let drainedCleanly = await draftQueue.drain(for: self)
            if !drainedCleanly {
                return false
            }
            guard sessionGeneration == initialGeneration else {
                return true
            }
            if shouldEnqueueOutgoingDraft && draftQueue.sequence == sequenceBeforeDrain {
                return false
            }
        }

        return !needsDraftPersistence
    }

    /// Flushes any dirty draft to `EditorDraftStore` (preserving it for later recovery) and closes the session.
    /// Opening and closing without edits writes zero bytes to the document and creates no draft.
    @discardableResult
    public func close() async -> Bool {
        openTransitionToken &+= 1
        let myTransitionToken = openTransitionToken
        await waitForInFlightRename()
        guard openTransitionToken == myTransitionToken else {
            return !needsDraftPersistence
        }
        let initialGeneration = sessionGeneration

        switch await flushOutgoingDraftIfNeeded(
            expectedTransitionToken: myTransitionToken,
            expectedGeneration: initialGeneration
        ) {
        case .superseded(let flushed):
            return flushed
        case .failed:
            if activeDocument != nil && (hasUnsavedChanges || needsDraftPersistence) {
                let message = lastDraftPersistenceError
                    ?? "Could not save a recovery copy before closing. Your current edits were kept safely."
                showDraftError(message)
                return false
            }
            _ = advanceGenerationAndResetActiveState(clearStatusMessage: false)
            return false
        case .flushed:
            _ = advanceGenerationAndResetActiveState(clearStatusMessage: true)
            return true
        }
    }

    /// Guarantees all in-flight disk saves and pending drafts settle cleanly before application quit.
    @discardableResult
    public func prepareForQuit() async -> Bool {
        await flushAutosave()
        draftQueue.cancelDebounce()

        if !isApplyingExternalRename && shouldEnqueueOutgoingDraft {
            enqueueCurrentDraftSave()
        }

        await waitForInFlightSaveAndRename()

        // Re-check after an in-flight save/rename in case concurrent edits queued a rebased draft.
        return await flushDraft()
    }

    // MARK: - Text & Selection Updates

    /// Updates editor text from UI bindings or programmatic callers, enforcing LF normalization
    /// and exact UTF-8 dirty detection.
    public func updateText(_ newText: String) {
        guard activeDocument != nil else { return }
        guard isEditable, pendingRecoverableDraft == nil else {
            if let pending = pendingRecoverableDraft {
                statusMessage = pendingRecoveryEditBlockedMessage(for: pending)
                activeStatusBannerIsDraftError = false
            }
            return
        }

        let normalized = EditorSourceNormalizer.normalizeToLF(newText)
        guard !SourceTextCodec.utf8BytesEqual(text, normalized) else { return }

        text = normalized
        onBufferChange?(.edit)

        recordTextChange()
    }

    /// Updates editor selection from UI bindings or programmatic callers.
    public func updateSelection(_ newSelection: EditorSelection) {
        let clamped = Self.clampSelection(newSelection, in: text)
        guard clamped.location != selection.location || clamped.length != selection.length else { return }

        selection = clamped
    }

    private static let reloadedMessage = "Reloaded changes from disk."

    /// Review state and the editor's disk read can finish in either order.
    /// Never dismiss a conflict, a draft warning, or a later revision.
    package func dismissReloadNotice(ifRead state: ReviewDocumentState?) {
        guard let state, state.id == documentID, state.currentRevision == baseRevision,
              state.isCurrentRevisionRead, statusMessage == Self.reloadedMessage else { return }
        dismissStatusMessage()
    }

    public func dismissStatusMessage() {
        statusMessage = nil
        activeStatusBannerIsDraftError = false
    }

    // MARK: - Saving (Standard & Post-Conflict Review)

    /// Install the app's writing policy. Merely opening a document (including
    /// one with a private recovery draft) never schedules a file write.
    package func startAutosaving(after delay: Duration = .milliseconds(650)) {
        autosaveDelay = delay
    }

    private func scheduleAutosave() {
        guard let delay = autosaveDelay else { return }
        guard hasEditedSinceOpenOrRecovery, hasUnsavedChanges || activeSaveTask != nil,
              !hasActiveConflict, !hasRecoverableDraft else {
            cancelAutosave()
            return
        }
        let now = ContinuousClock.now
        let first = firstPendingEdit ?? now
        firstPendingEdit = first
        // Keep saving during an uninterrupted writing session, too.
        let deadline = min(now + delay, first + .seconds(5))
        pendingAutosave?.cancel()
        pendingAutosave = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self else { return }
            await self.pendingFileMove?.value
            await self.waitForInFlightSaveAndRename()
            guard !Task.isCancelled else { return }
            self.pendingAutosave = nil
            self.firstPendingEdit = nil
            await self.save()
        }
    }

    private func cancelAutosave() {
        pendingAutosave?.cancel()
        pendingAutosave = nil
        firstPendingEdit = nil
    }

    /// Join a write already in flight and include edits made while it was
    /// running. Failed or conflicting writes fall back to private recovery.
    package func flushAutosave() async {
        guard savesAutomatically else { return }
        let generation = sessionGeneration
        await pendingFileMove?.value
        await waitForInFlightSaveAndRename()
        while sessionGeneration == generation, pendingAutosave != nil {
            cancelAutosave()
            await save()
            await waitForInFlightSaveAndRename()
        }
    }

    /// Saves the active Markdown document atomically via `HumanMarkdownSaveService.save`
    /// using the base SHA-256 revision. Refuses to overwrite an active conflict.
    @discardableResult
    public func save() async -> MarkdownEditorSaveOutcome {
        let generation = sessionGeneration
        await pendingFileMove?.value
        guard sessionGeneration == generation else { return .unavailable }
        guard !saveState.isSaving, activeSaveTask == nil else {
            return .unavailable
        }

        await waitForInFlightRename()

        guard sessionGeneration == generation, let active = activeDocument else {
            return .unavailable
        }
        guard isEditable, pendingRecoverableDraft == nil, !saveState.isSaving, activeSaveTask == nil, conflict == nil else {
            return .unavailable
        }
        guard hasUnsavedChanges else {
            if case .failed = saveState {
                saveState = .clean
            }
            return .noChanges
        }

        return await performSave(
            active: active,
            expectedRevision: active.baseRevision,
            referenceEditorText: active.baseEditorText,
            referenceRawData: active.baseRawData,
            referenceProfile: active.encodingProfile,
            isConflictReviewSave: false
        )
    }

    /// Saves the active Markdown document after explicit conflict review, passing the latest
    /// compared on-disk SHA-256 revision so any third edit on disk is detected instead of overwritten.
    @discardableResult
    public func saveAfterConflictReview() async -> MarkdownEditorSaveOutcome {
        let generation = sessionGeneration
        let reviewedRevision = comparedDiskState?.revision
        await pendingFileMove?.value
        guard !saveState.isSaving, activeSaveTask == nil else {
            return .unavailable
        }

        await waitForInFlightRename()

        guard sessionGeneration == generation,
              let active = activeDocument,
              let compared = comparedDiskState,
              compared.revision == reviewedRevision,
              conflict != nil else {
            return .unavailable
        }
        guard isEditable, pendingRecoverableDraft == nil, !saveState.isSaving, activeSaveTask == nil else {
            return .unavailable
        }

        return await performSave(
            active: active,
            expectedRevision: compared.revision,
            referenceEditorText: compared.editorText,
            referenceRawData: compared.rawData,
            referenceProfile: compared.encodingProfile,
            isConflictReviewSave: true
        )
    }

    /// Replaces the active conflicted draft with the current on-disk file and discards the persisted draft.
    @discardableResult
    public func useDiskVersion() async -> Bool {
        guard let active = activeDocument,
              let expectedComparedRevision = comparedDiskState?.revision,
              conflict != nil, !saveState.isSaving, activeSaveTask == nil else {
            return false
        }

        // The confirmation applies only to the buffer and comparison the writer saw.
        let myGeneration = sessionGeneration
        let transition = openTransitionToken
        let targetDocID = active.documentID
        let targetLibrary = active.library
        let editSequenceAtStart = localEditSequence
        externalRefreshToken += 1
        let myRefreshToken = externalRefreshToken

        func decisionIsCurrent() -> Bool {
            sessionGeneration == myGeneration && openTransitionToken == transition
                && externalRefreshToken == myRefreshToken && localEditSequence == editSequenceAtStart
                && activeDocument?.documentID == targetDocID && activeRenameTask == nil
                && !saveState.isSaving && activeSaveTask == nil && conflict != nil
                && comparedDiskState?.revision == expectedComparedRevision
        }

        // A failed read, failed discard or superseded choice must not strand edits
        // whose debounce was cancelled here or by the rename.
        defer {
            if sessionGeneration == myGeneration, activeDocument?.documentID == targetDocID,
               !isApplyingExternalRename, shouldEnqueueOutgoingDraft {
                draftQueue.cancelDebounce()
                enqueueCurrentDraftSave()
            }
        }

        await waitForInFlightRename()
        guard decisionIsCurrent() else { return false }
        draftQueue.cancelDebounce()
        _ = await draftQueue.drain(for: self)
        guard decisionIsCurrent() else { return false }

        let diskRead = await diskIO.readRegularMarkdownFile(
            relativePath: targetDocID.relativePath,
            in: targetLibrary,
            maxBytes: maxEditableBytes
        )
        guard decisionIsCurrent(), !draftQueue.hasWork else { return false }

        let diskSnapshot: DiskDocumentSnapshot
        switch diskRead {
        case .success(let snapshot):
            diskSnapshot = snapshot
        case .failure(let rejection):
            saveState = .failed("Couldn’t reopen the saved file. \(rejection.userFacingMessage) We kept your changes.")
            return false
        }

        // Refuse to discard the writer's draft if a new third edit landed on disk since comparison.
        if diskSnapshot.revision != expectedComparedRevision {
            comparedDiskState = diskSnapshot
            comparedDiskRevision = diskSnapshot.revision
            conflict = EditorConflictState(
                diskText: diskSnapshot.editorText,
                diskRevisionLabel: Self.shortRevision(diskSnapshot.revision),
                diskModifiedAt: diskSnapshot.modifiedAt,
                reason: "The saved file changed again. Compare the latest version with your changes before discarding them."
            )
            saveState = .conflict
            statusMessage = "Your changes are still here. Check the latest version before discarding them."
            activeStatusBannerIsDraftError = false
            return false
        }

        // Guard implicit discard with prior-ownership check:
        // Never discard a draft slot this session does not own (such as a hidden prior draft
        // behind temporarily blocked Drafts/ or a rename destination collision), and never
        // pass an unguarded `upToVersion: nil` from implicit conflict resolution.
        if !requiresPriorDraftCheckBeforePersist, pendingRecoverableDraft == nil,
           let version = draftQueue.persistedVersion {
            // Close and document switches must flush even if the old copy was
            // current when we started removing it. Keep ownership for a failed discard.
            draftQueue.markChanged()
            do {
                let outcome = try await draftStore.discard(for: targetDocID, upToVersion: version)
                guard sessionGeneration == myGeneration, activeDocument?.documentID == targetDocID,
                      draftQueue.persistedVersion == version else { return false }
                draftQueue.persistedVersion = nil
                if case .ignoredStale(let currentVersion) = outcome {
                    draftQueue.advanceVersion(to: currentVersion)
                    requiresPriorDraftCheckBeforePersist = true
                }
            } catch {
                guard decisionIsCurrent() else { return false }
                let message = Self.userFacingDraftError(error, action: "discard changes")
                lastDraftPersistenceError = message
                saveState = .failed("\(message) We kept your changes.")
                return false
            }
        }

        guard decisionIsCurrent(), !draftQueue.hasWork, var latestActive = activeDocument else { return false }

        latestActive.rebase(onto: diskSnapshot)
        latestActive.relocatedFrom = nil
        latestActive.draftCreatedAt = nil
        activeDocument = latestActive

        baseRevision = diskSnapshot.revision
        comparedDiskState = nil
        comparedDiskRevision = nil
        conflict = nil
        pendingRecoverableDraft = nil
        draftRecovery = nil
        encodingProfile = diskSnapshot.encodingProfile
        isDiskFileMissing = false
        isEditable = true
        hasUnsavedChanges = false
        draftQueue.markSettled()
        draftQueue.persistedVersion = nil
        lastDraftPersistenceError = nil
        activeStatusBannerIsDraftError = false
        statusMessage = "Opened the saved file."
        saveState = .clean
        localEditSequence += 1

        let clampedSelection = Self.clampSelection(selection, in: diskSnapshot.editorText)
        applyProgrammaticTextAndSelection(
            text: diskSnapshot.editorText,
            selection: clampedSelection,
            resetUndo: true
        )

        if let preCollision = ownedPreCollisionSourceDraft,
           preCollision.documentID != targetDocID {
            ownedPreCollisionSourceDraft = nil
            enqueueVerifiedDiscard(for: preCollision.documentID, upToVersion: preCollision.version, generation: myGeneration)
        }

        if requiresPriorDraftCheckBeforePersist {
            await reconcilePriorDraftAfterSettledCleanState(
                for: targetDocID,
                generation: myGeneration
            )
        }

        return true
    }

    // MARK: - Draft Recovery & Discard

    private func refreshChangedChoice(from sourceDocumentID: DocumentID, isCurrent: () -> Bool) async -> String? {
        // A changed choice needs the live file's revision and identity, including
        // a replacement or deletion the file monitor hasn't delivered yet.
        let refresh = await refreshFromDisk()
        guard isCurrent(), let current = activeDocument else { return nil }
        if case .failed(let message) = refresh { return message }
        let targetDocID = current.documentID
        let missing = isDiskFileMissing
        let knownRename = current.renameHintOnOpen == sourceDocumentID || current.relocatedFrom == sourceDocumentID
        let health = await draftStorageInspector.inspect(draftsDirectoryURL: draftStore.draftsDirectoryURL)
        guard isCurrent() else { return nil }
        if case .blocked(let detail) = health {
            let message = "Could not verify recovery storage (\(detail))."
            showDraftError(message)
            return message
        }
        let (outcome, invalidSource, nextVersion) = await draftStore.editorRestoreOutcome(
            for: targetDocID, revision: missing ? nil : current.baseRevision,
            identity: missing ? nil : current.baseFilesystemIdentity,
            renamedFrom: knownRename ? sourceDocumentID : nil, library: current.library
        )
        guard isCurrent(), isDiskFileMissing == missing,
              activeDocument?.baseRevision == current.baseRevision,
              activeDocument?.baseFilesystemIdentity == current.baseFilesystemIdentity else { return nil }
        draftQueue.advanceVersion(to: nextVersion - 1)
        _ = applyRestoreOutcome(outcome, storageHealth: health, invalidRecordSourceID: invalidSource)
        isEditable = pendingRecoverableDraft == nil && !missing
        return nil
    }

    /// Recovers the persisted draft surfaced in `draftRecovery`, relocating a renamed draft if needed
    /// and entering side-by-side conflict review if disk contents diverged from the draft's base.
    @discardableResult
    public func recoverDraft() async -> MarkdownEditorRecoveryOutcome {
        guard let active = activeDocument,
              let pending = pendingRecoverableDraft,
              !saveState.isSaving,
              activeSaveTask == nil else {
            return .nothingToRecover
        }

        guard case .valid(let draft, let sourceDocumentID, let relocatedFrom, _) = pending else {
            return .failed("The recovery copy is unreadable and cannot be recovered. You can discard it safely.")
        }

        let myGeneration = sessionGeneration
        let targetDocID = active.documentID
        let targetLibrary = active.library
        externalRefreshToken += 1
        let myRefreshToken = externalRefreshToken

        let transition = openTransitionToken
        var recoveredDraft = draft
        func choiceIsCurrent() -> Bool {
            guard case .valid(let current, let source, _, _) = pendingRecoverableDraft else { return false }
            return sessionGeneration == myGeneration && openTransitionToken == transition
                && externalRefreshToken == myRefreshToken && activeDocument?.documentID == targetDocID
                && activeRenameTask == nil && !saveState.isSaving && activeSaveTask == nil
                && source == recoveredDraft.documentID && current.version == recoveredDraft.version
        }

        await waitForInFlightRename()
        guard choiceIsCurrent() else { return .superseded }
        let decodedBase = await diskIO.decodeDraftBase(draft.baseRawData)
        guard choiceIsCurrent() else { return .superseded }
        guard let decodedBase else {
            let message = "Neon Ink can’t recover these changes because the original text isn’t valid UTF-8."
            statusMessage = message
            activeStatusBannerIsDraftError = false
            return .failed(message)
        }

        var ownsTargetDraftSlot = true
        var destinationCollisionDetail: String?
        do {
            let result = try await draftStore.recoverPresentedDraft(draft, to: targetDocID, updatedAt: nowProvider())
            guard choiceIsCurrent() else { return .superseded }
            guard let relocateOutcome = result else {
                if let message = await refreshChangedChoice(from: sourceDocumentID, isCurrent: choiceIsCurrent) {
                    return .failed(message)
                }
                return .superseded
            }
            switch relocateOutcome {
            case .relocated(let migrated):
                guard migrated.baseRevision == draft.baseRevision,
                      SourceTextCodec.utf8BytesEqual(migrated.editedText, draft.editedText) else {
                    applyDestinationRestoreState(for: targetDocID, baseRevision: active.baseRevision, loadResult: .loaded(migrated), isAfterRename: false)
                    return .superseded
                }
                recoveredDraft = migrated
                // Relocation already unlinked the source. Even if the final read
                // is superseded, the next action must address the moved copy.
                if sourceDocumentID != targetDocID {
                    retargetPendingDraft(migrated, from: sourceDocumentID)
                }
            case .destinationAlreadyHasDraft:
                // Keep the user's chosen draft from sourceDocumentID in the editor while
                // protecting the pre-existing destination draft at targetDocID from overwrite.
                ownsTargetDraftSlot = false
                destinationCollisionDetail = "Restored changes from “\(sourceDocumentID.relativePath)”, keeping the existing recovery copy for “\(targetDocID.relativePath)” untouched. \(Self.pausedDraftWarning)"
            case .sourceNotFound:
                return .failed("The recovery copy is no longer present on disk.")
            case .invalidSourceRecord(let reason):
                return .failed(Self.invalidDraftSummary(reason))
            }
        } catch let draftError as EditorDraftStoreError {
            guard choiceIsCurrent() else { return .superseded }
            if case .invalidDraft(let reason) = draftError {
                let storageHealth = await draftStorageInspector.inspect(
                    draftsDirectoryURL: draftStore.draftsDirectoryURL
                )
                guard choiceIsCurrent() else { return .superseded }
                if case .blocked = storageHealth {
                    let message = Self.userFacingDraftError(draftError, action: "move the recovery copy")
                    showDraftError(message)
                    return .failed(message)
                }
                ownsTargetDraftSlot = false
                destinationCollisionDetail = "Restored changes from “\(sourceDocumentID.relativePath)”, keeping the unreadable recovery copy for “\(targetDocID.relativePath)” untouched (\(Self.invalidDraftSummary(reason))). \(Self.pausedDraftWarning)"
            } else {
                let message = Self.userFacingDraftError(draftError, action: "move the recovery copy")
                showDraftError(message)
                return .failed(message)
            }
        } catch {
            guard choiceIsCurrent() else { return .superseded }
            let message = Self.userFacingDraftError(error, action: "move the recovery copy")
            showDraftError(message)
            return .failed(message)
        }

        // Relocation and storage checks can take long enough for a file monitor
        // refresh to finish. Compare only after those operations have settled.
        guard choiceIsCurrent(), let beforeRead = activeDocument else { return .superseded }
        let wasMissing = isDiskFileMissing
        let latestDiskResult = await diskIO.readRegularMarkdownFile(
            relativePath: targetDocID.relativePath,
            in: targetLibrary,
            maxBytes: maxEditableBytes
        )
        guard choiceIsCurrent(), var latestActive = activeDocument,
              wasMissing == isDiskFileMissing, beforeRead.baseRevision == latestActive.baseRevision,
              beforeRead.baseFilesystemIdentity == latestActive.baseFilesystemIdentity else { return .superseded }

        let currentDiskSnapshot: DiskDocumentSnapshot?
        let diskReadFailure: MarkdownEditorOpenRejection?
        switch latestDiskResult {
        case .success(let snapshot):
            currentDiskSnapshot = snapshot
            diskReadFailure = nil
        case .failure(let rejection):
            currentDiskSnapshot = nil
            diskReadFailure = rejection
        }

        latestActive.baseRawData = recoveredDraft.baseRawData
        latestActive.baseRevision = recoveredDraft.baseRevision
        latestActive.baseEditorText = decodedBase.editorText
        latestActive.encodingProfile = recoveredDraft.encodingProfile
        latestActive.baseFilesystemIdentity = currentDiskSnapshot?.filesystemIdentity ?? recoveredDraft.baseFilesystemIdentity
        latestActive.relocatedFrom = recoveredDraft.relocatedFrom ?? relocatedFrom
        latestActive.draftCreatedAt = recoveredDraft.createdAt
        activeDocument = latestActive

        baseRevision = recoveredDraft.baseRevision
        encodingProfile = recoveredDraft.encodingProfile
        pendingRecoverableDraft = nil
        draftRecovery = nil
        isDiskFileMissing = (diskReadFailure == .fileMissing)
        isEditable = true
        if ownsTargetDraftSlot {
            draftQueue.advanceVersion(to: recoveredDraft.version)
            draftQueue.persistedVersion = recoveredDraft.version
            draftQueue.markSettled()
            lastDraftPersistenceError = nil
            activeStatusBannerIsDraftError = false
            requiresPriorDraftCheckBeforePersist = false
            ownedPreCollisionSourceDraft = nil
        } else {
            draftQueue.invalidatePersistence()
            lastDraftPersistenceError = destinationCollisionDetail
            activeStatusBannerIsDraftError = (destinationCollisionDetail != nil)
            requiresPriorDraftCheckBeforePersist = true
            if sourceDocumentID != targetDocID {
                ownedPreCollisionSourceDraft = (documentID: sourceDocumentID, version: recoveredDraft.version)
            }
        }

        let normalizedDraftText = EditorSourceNormalizer.normalizeToLF(recoveredDraft.editedText)
        let restoredSelection = Self.clampSelection(
            recoveredDraft.selection,
            in: normalizedDraftText
        )
        applyProgrammaticTextAndSelection(
            text: normalizedDraftText,
            selection: restoredSelection,
            resetUndo: true
        )
        localEditSequence += 1
        cancelAutosave()
        hasEditedSinceOpenOrRecovery = false
        hasUnsavedChanges = !SourceTextCodec.utf8BytesEqual(text, latestActive.baseEditorText)

        if let disk = currentDiskSnapshot {
            if disk.revision != recoveredDraft.baseRevision {
                comparedDiskState = disk
                comparedDiskRevision = disk.revision
                conflict = EditorConflictState(
                    diskText: disk.editorText,
                    diskRevisionLabel: Self.shortRevision(disk.revision),
                    diskModifiedAt: disk.modifiedAt,
                    reason: "The file changed since your last edit. Compare it with your changes before saving."
                )
                saveState = .conflict
                statusMessage = ownsTargetDraftSlot ? nil : destinationCollisionDetail
                return .recovered(hasConflict: true)
            } else {
                comparedDiskState = nil
                comparedDiskRevision = nil
                conflict = nil
                saveState = hasUnsavedChanges ? .dirty : .clean
                if ownsTargetDraftSlot && !hasUnsavedChanges {
                    settleRestoredBase()
                    statusMessage = nil
                    return .recovered(hasConflict: false)
                }
                statusMessage = ownsTargetDraftSlot
                    ? (savesAutomatically
                        ? "Changes restored. Your next edit or ⌘S will save them to the file."
                        : "Restored your changes. Save when ready to update the file on disk.")
                    : destinationCollisionDetail
                return .recovered(hasConflict: false)
            }
        } else if let failure = diskReadFailure {
            comparedDiskState = nil
            comparedDiskRevision = nil
            conflict = nil
            saveState = .failed("Recovered your changes, but the file on disk could not be read: \(failure.userFacingMessage)")
            statusMessage = ownsTargetDraftSlot ? nil : destinationCollisionDetail
            return .recovered(hasConflict: false)
        }

        return .recovered(hasConflict: false)
    }

    /// Deliberately discards the persisted recoverable draft without touching the file on disk
    /// or drafts belonging to any other document.
    @discardableResult
    public func discardDraft() async -> MarkdownEditorDiscardOutcome {
        guard let active = activeDocument,
              let pending = pendingRecoverableDraft, draftRecovery?.canDiscard != false else {
            return .nothingToDiscard
        }

        let myGeneration = sessionGeneration
        let targetDocID = active.documentID
        let discardTargetID = pending.sourceDocumentID
        externalRefreshToken += 1
        let myRefreshToken = externalRefreshToken
        let transition = openTransitionToken
        let offered: EditorDraft?
        switch pending {
        case .valid(let draft, _, _, _):
            offered = draft
        case .invalid:
            offered = nil
        }
        func choiceIsCurrent() -> Bool {
            sessionGeneration == myGeneration && openTransitionToken == transition
                && externalRefreshToken == myRefreshToken && activeRenameTask == nil
                && activeDocument?.documentID == targetDocID
                && pendingRecoverableDraft?.sourceDocumentID == discardTargetID
        }

        await waitForInFlightRename()
        guard choiceIsCurrent() else { return .superseded }
        _ = await draftQueue.drain(for: self)
        guard choiceIsCurrent() else { return .superseded }

        let discardResult: EditorDraftDiscardOutcome
        do {
            discardResult = try await draftStore.discardPresentedDraft(for: discardTargetID, offered: offered)
        } catch {
            guard choiceIsCurrent() else { return .superseded }
            let message = Self.userFacingDraftError(error, action: "discard changes")
            showDraftError(message)
            return .failed(message)
        }

        guard choiceIsCurrent() else { return .superseded }
        guard case .discarded = discardResult else {
            if case .ignoredStale(let version) = discardResult, discardTargetID == targetDocID {
                draftQueue.advanceVersion(to: version)
            }
            if let message = await refreshChangedChoice(from: discardTargetID, isCurrent: choiceIsCurrent) {
                return .failed(message)
            }
            return .superseded
        }

        pendingRecoverableDraft = nil
        draftRecovery = nil
        isEditable = !isDiskFileMissing
        lastDraftPersistenceError = nil
        activeStatusBannerIsDraftError = false
        statusMessage = "Unsaved changes discarded."

        if discardTargetID != targetDocID {
            // Discarding a renamed source leaves the destination slot untouched.
            requiresPriorDraftCheckBeforePersist = true
            await reconcilePriorDraftAfterSettledCleanState(
                for: targetDocID,
                generation: myGeneration
            )
        } else {
            if let offered { draftQueue.advanceVersion(to: offered.version) }
            requiresPriorDraftCheckBeforePersist = false
        }

        // If any unsaved edits exist once recovery is cleared and slot is owned, schedule persistence now.
        if hasUnsavedChanges && pendingRecoverableDraft == nil && !requiresPriorDraftCheckBeforePersist {
            draftQueue.markChanged()
            draftQueue.scheduleSave(for: self)
        }

        return .discarded
    }

    // MARK: - Return to Reader

    /// Flushes any pending draft write and notifies `onReturnToReader` with a safe UTF-16 cursor offset.
    @discardableResult
    public func returnToReader(sourceUTF16Offset: Int? = nil) async -> MarkdownEditorReturnToReaderRequest? {
        guard let active = activeDocument else {
            return nil
        }

        let myGeneration = sessionGeneration
        let targetDocID = active.documentID
        let rawOffset = sourceUTF16Offset ?? selection.location
        let snappedOffset = UTF16TextUtilities.snapToInsertionBoundary(rawOffset, in: text as NSString)

        await flushAutosave()
        guard sessionGeneration == myGeneration, activeDocument?.documentID == targetDocID else { return nil }
        let flushed = await flushDraft()
        guard sessionGeneration == myGeneration,
              activeDocument?.documentID == targetDocID else {
            return nil
        }

        let request = MarkdownEditorReturnToReaderRequest(
            documentID: targetDocID,
            sourceUTF16Offset: snappedOffset,
            hasUnsavedChanges: hasUnsavedChanges,
            draftFlushed: flushed
        )
        onReturnToReader?(request)
        return request
    }

    // MARK: - External Reload, Conflict & Rename Handling

    /// Handles an external filesystem change notification (for example from `LibraryChangeMonitor`
    /// or an MCP agent write). Reloads clean documents automatically and preserves both versions
    /// in side-by-side conflict state when the writer has unsaved edits.
    @discardableResult
    public func handleExternalChange(
        for changedDocumentID: DocumentID,
        currentRevision: String? = nil
    ) async -> MarkdownEditorExternalRefreshOutcome {
        // Wait for any in-flight save or rename to settle so we never race our own atomic rename
        // or miss a newly relocated active document ID.
        await waitForInFlightSaveAndRename()

        guard let settledActive = activeDocument, settledActive.documentID == changedDocumentID else {
            return .ignored
        }

        let hasDegradedDiskState: Bool
        if isDiskFileMissing || (!isEditable && pendingRecoverableDraft == nil) {
            hasDegradedDiskState = true
        } else if case .failed = saveState {
            hasDegradedDiskState = true
        } else {
            hasDegradedDiskState = false
        }

        if let currentRevision, !hasDegradedDiskState {
            if currentRevision == settledActive.baseRevision && conflict == nil {
                return .unchanged
            }
            if currentRevision == comparedDiskState?.revision && conflict != nil {
                return .unchanged
            }
        }

        return await refreshFromDisk()
    }

    /// Re-reads the currently open document from disk off `MainActor` and reconciles against
    /// the live editing state.
    @discardableResult
    public func refreshFromDisk() async -> MarkdownEditorExternalRefreshOutcome {
        await refreshFromDisk(after: nil)
    }

    package func refreshFromDisk(after save: EditorSaveReceipt?) async -> MarkdownEditorExternalRefreshOutcome {
        guard let active = activeDocument else {
            return .ignored
        }

        await waitForInFlightSaveAndRename()

        guard let settledActive = activeDocument,
              settledActive.documentID == active.documentID || settledActive.relocatedFrom == active.documentID else {
            return .ignored
        }

        let myGeneration = sessionGeneration
        let myRefreshToken = externalRefreshToken
        let targetDocID = settledActive.documentID
        let targetLibrary = settledActive.library

        let diskResult = await diskIO.readRegularMarkdownFile(
            relativePath: targetDocID.relativePath,
            in: targetLibrary,
            maxBytes: maxEditableBytes
        )

        guard sessionGeneration == myGeneration,
              externalRefreshToken == myRefreshToken,
              !saveState.isSaving,
              activeSaveTask == nil,
              activeRenameTask == nil,
              var latestActive = activeDocument,
              latestActive.documentID == targetDocID else {
            return .ignored
        }

        switch diskResult {
        case .failure(.fileMissing):
            isDiskFileMissing = true
            if hasUnsavedChanges || pendingRecoverableDraft != nil {
                if shouldEnqueueOutgoingDraft {
                    draftQueue.cancelDebounce()
                    enqueueCurrentDraftSave()
                }
                saveState = .failed("This file was removed on disk. We kept your unsaved changes.")
            } else {
                isEditable = false
                saveState = .failed("This file was removed on disk.")
            }
            return .fileMissing

        case .failure(let rejection):
            if shouldEnqueueOutgoingDraft {
                draftQueue.cancelDebounce()
                enqueueCurrentDraftSave()
            }
            let message = rejection.userFacingMessage
            saveState = .failed("Could not reload changes from disk: \(message)")
            return .failed(message)

        case .success(let disk):
            isDiskFileMissing = false
            if disk.revision == latestActive.baseRevision {
                if let freshIdentity = disk.filesystemIdentity,
                   latestActive.baseFilesystemIdentity != freshIdentity {
                    latestActive.baseFilesystemIdentity = freshIdentity
                    activeDocument = latestActive
                }
                isEditable = (pendingRecoverableDraft == nil)
                if conflict != nil {
                    comparedDiskState = nil
                    comparedDiskRevision = nil
                    conflict = nil
                    saveState = hasUnsavedChanges ? .dirty : .clean
                    settleRestoredBase()
                    scheduleAutosave()
                    statusMessage = "The file on disk matches your editing base again."
                    activeStatusBannerIsDraftError = false
                } else if case .failed = saveState {
                    saveState = hasUnsavedChanges ? .dirty : .clean
                    if hasUnsavedChanges { scheduleAutosave() }
                }
                return .unchanged
            }

            if hasUnsavedChanges || conflict != nil {
                isEditable = (pendingRecoverableDraft == nil)
                if conflict != nil && comparedDiskState?.revision == disk.revision {
                    comparedDiskState = disk
                    comparedDiskRevision = disk.revision
                    saveState = .conflict
                    return .unchanged
                }

                // Preserve both versions and ensure the human draft is durable on disk.
                if shouldEnqueueOutgoingDraft {
                    draftQueue.cancelDebounce()
                    enqueueCurrentDraftSave()
                }
                let reason: String
                if conflict != nil {
                    reason = "The saved file changed again while you were comparing. Compare the latest version with your changes before saving."
                } else {
                    reason = "The saved file changed while you were editing. Compare it with your changes before saving."
                }
                comparedDiskState = disk
                comparedDiskRevision = disk.revision
                conflict = EditorConflictState(
                    diskText: disk.editorText,
                    diskRevisionLabel: Self.shortRevision(disk.revision),
                    diskModifiedAt: disk.modifiedAt,
                    reason: reason
                )
                saveState = .conflict
                return .conflictDetected(diskRevision: disk.revision)
            }

            // Clean reload: update base and text without dropping any unacknowledged recoverable draft.
            latestActive.rebase(onto: disk)
            activeDocument = latestActive

            baseRevision = disk.revision
            encodingProfile = disk.encodingProfile
            isEditable = (pendingRecoverableDraft == nil)
            saveState = .clean
            statusMessage = save?.matches(revision: disk.revision, identity: disk.filesystemIdentity) == true
                ? nil : Self.reloadedMessage
            activeStatusBannerIsDraftError = false

            let safeSelection = EditorSourceChange(from: text, to: disk.editorText).remap(selection)
            applyProgrammaticTextAndSelection(
                text: disk.editorText,
                selection: safeSelection,
                resetUndo: true
            )

            if let pending = pendingRecoverableDraft,
               case .valid(let draft, let sourceID, let relocatedFrom, _) = pending {
                let updatedRelation: EditorDraftDiskRelation = (draft.baseRevision == disk.revision)
                    ? .matchesBase
                    : .externallyModified(currentDiskRevision: disk.revision)
                pendingRecoverableDraft = .valid(
                    draft: draft,
                    sourceDocumentID: sourceID,
                    relocatedFrom: relocatedFrom,
                    diskRelation: updatedRelation
                )
                draftRecovery = Self.makeRecoveryState(
                    for: draft,
                    relocatedFrom: relocatedFrom,
                    diskRelation: updatedRelation
                )
            }

            return .reloaded(revision: disk.revision)
        }
    }

    /// Relocates persisted drafts following external document renames (e.g. `LibraryReconciliation.renamed`)
    /// and updates the active open document identity without losing unsaved edits.
    @discardableResult
    public func handleExternalRenames(_ renames: [DocumentID: DocumentID], operationID: UUID? = nil, partial: Bool = false) async -> Bool {
        guard !renames.isEmpty else { return true }

        guard renames.allSatisfy({ $0.key.libraryID == $0.value.libraryID }) else { return false }

        let priorRenameTask = activeRenameTask
        activeRenameID &+= 1
        let myRenameID = activeRenameID

        let renameTask = Task<Bool, Never> { @MainActor [weak self] in
            defer {
                if let self, self.activeRenameID == myRenameID {
                    self.activeRenameTask = nil
                }
            }
            if let priorRenameTask {
                _ = await priorRenameTask.value
            }
            guard let self else { return false }

            // Serialize against any in-flight save so handleSaveCompletion never observes a
            // renamed active documentID and strands saveState in .saving.
            await self.waitForInFlightSave()

            return await self.performExternalRenames(renames, operationID: operationID, partial: partial)
        }

        activeRenameTask = renameTask
        let result = await renameTask.value
        if activeRenameID == myRenameID {
            activeRenameTask = nil
        }
        return result
    }

    private func performExternalRenames(_ renames: [DocumentID: DocumentID], operationID: UUID?, partial: Bool) async -> Bool {
        let activeOldID = activeDocument?.documentID
        // Keep the active draft and every move into its occupied slot in place.
        if let activeOldID, let destination = renames[activeOldID],
           case .failure = MarkdownEditorDiskIO.validateRelativeMarkdownPath(destination.relativePath) {
            let incoming = Dictionary(grouping: renames, by: \.value)
            var independent = renames
            var blocked = [activeOldID]
            while let source = blocked.popLast() {
                guard independent.removeValue(forKey: source) != nil else { continue }
                blocked.append(contentsOf: incoming[source]?.map(\.key) ?? [])
            }
            if !independent.isEmpty {
                _ = await performExternalRenames(independent, operationID: operationID, partial: partial)
            } else {
                committedDraftRenameID = operationID
            }
            return false
        }
        let myGeneration = sessionGeneration

        let flushOK: Bool
        if let activeOldID,
           renames[activeOldID] != nil || renames.values.contains(activeOldID) {
            flushOK = await flushDraft()
        } else {
            flushOK = await draftQueue.drain(for: self)
        }

        guard sessionGeneration == myGeneration else {
            return flushOK
        }

        let hadUnverifiedPriorDraftBeforeRename = requiresPriorDraftCheckBeforePersist
        var preRenameOwnedDraftVersion: UInt64? = (!hadUnverifiedPriorDraftBeforeRename && flushOK)
            ? draftQueue.persistedVersion
            : nil

        // Hold back new debounced or queued draft actions while applyRenames and destination
        // inspection are in flight so keystrokes typed during awaits never queue stale work
        // against the pre-rename DocumentID.
        draftQueue.cancelDebounce()
        isApplyingExternalRename = true
        defer {
            isApplyingExternalRename = false
            resumeDeferredDraftWorkAfterRename()
        }

        let outcomes: [DocumentID: EditorDraftRelocateOutcome]
        var applyRenamesError: Error?
        do {
            await beforeDraftRenameForTesting?()
            let result = try await draftStore.renameEditorDrafts(
                renames, operationID: operationID, partial: partial, activeID: activeOldID, ownedVersion: preRenameOwnedDraftVersion, updatedAt: nowProvider()
            )
            committedDraftRenameID = operationID
            outcomes = result.outcomes
            preRenameOwnedDraftVersion = result.verifiedVersion
        } catch {
            outcomes = [:]
            applyRenamesError = error
        }

        guard sessionGeneration == myGeneration,
              let currentActive = activeDocument,
              let oldID = activeOldID,
              currentActive.documentID == oldID else {
            if let applyRenamesError, sessionGeneration == myGeneration {
                let message = Self.userFacingDraftError(applyRenamesError, action: "move the recovery copy")
                showDraftError(message)
                return false
            }
            return flushOK && applyRenamesError == nil
        }

        guard let newID = renames[oldID] else {
            if let applyRenamesError {
                let message = Self.userFacingDraftError(applyRenamesError, action: "move the recovery copy")
                showDraftError(message)
                return false
            }

            if let pending = pendingRecoverableDraft,
               case .valid(_, let sourceID, _, let relation) = pending,
               let outcome = outcomes[sourceID],
               case .relocated(let migrated) = outcome {
                let relocatedOrigin = migrated.relocatedFrom ?? sourceID
                pendingRecoverableDraft = .valid(
                    draft: migrated,
                    sourceDocumentID: migrated.documentID,
                    relocatedFrom: relocatedOrigin,
                    diskRelation: relation
                )
                draftRecovery = Self.makeRecoveryState(
                    for: migrated,
                    relocatedFrom: relocatedOrigin,
                    diskRelation: relation
                )
            }

            // If another renamed file relocated its draft into the active document's slot,
            // protect and surface it instead of silently allowing future edits to overwrite it.
            let relocatedIntoActive = outcomes.values.contains { outcome in
                if case .relocated(let migrated) = outcome {
                    return migrated.documentID == oldID
                }
                return false
            }
            if relocatedIntoActive {
                draftQueue.persistedVersion = nil
                requiresPriorDraftCheckBeforePersist = true
                if !hasUnsavedChanges && conflict == nil && pendingRecoverableDraft == nil {
                    await reconcilePriorDraftAfterSettledCleanState(for: oldID, generation: myGeneration)
                }
            }

            return flushOK
        }

        if newID == oldID {
            if let applyRenamesError {
                let message = Self.userFacingDraftError(applyRenamesError, action: "move the recovery copy")
                showDraftError(message)
                return false
            }
            return flushOK
        }

        draftQueue.pruneQueuedDraftActions(for: oldID)
        draftQueue.pruneQueuedDraftActions(for: newID)

        let storageHealth = await draftStorageInspector.inspect(
            draftsDirectoryURL: draftStore.draftsDirectoryURL
        )
        let storageIsBlocked: Bool
        if case .blocked = storageHealth {
            storageIsBlocked = true
        } else {
            storageIsBlocked = false
        }

        let outcomeForOldID = outcomes[oldID]
        let relocatedDraftFromOldID: EditorDraft?
        if applyRenamesError == nil,
           !storageIsBlocked,
           let outcomeForOldID,
           case .relocated(let migrated) = outcomeForOldID {
            relocatedDraftFromOldID = migrated
        } else {
            relocatedDraftFromOldID = nil
        }

        let destination = relocatedDraftFromOldID == nil ? await draftStore.inspectDraftSlot(newID) : nil
        let destinationLoadResult = destination?.record
        let destinationNextVersion = destination?.nextVersion ?? 0

        guard sessionGeneration == myGeneration,
              var latestActive = activeDocument,
              latestActive.documentID == oldID else {
            return false
        }

        latestActive.documentID = newID
        latestActive.relocatedFrom = latestActive.relocatedFrom ?? oldID
        latestActive.followedMove = operationID
        activeDocument = latestActive
        documentID = newID
        isDiskFileMissing = false

        if case .failed = saveState {
            if conflict != nil {
                saveState = .conflict
            } else {
                saveState = hasUnsavedChanges ? .dirty : .clean
            }
        }

        if let migrated = relocatedDraftFromOldID {
            return acceptRelocatedDraft(
                migrated, from: oldID, active: latestActive, owned: preRenameOwnedDraftVersion != nil,
                flushOK: flushOK
            )
        }

        // Source draft was NOT cleanly relocated into newID (.destinationAlreadyHasDraft,
        // .sourceNotFound, .invalidSourceRecord, blocked storage, or applyRenames failure).
        // Never assume ownership of newID's draft slot without verifying it is empty.
        draftQueue.persistedVersion = nil

        if let pending = pendingRecoverableDraft {
            isEditable = false
            switch pending {
            case .valid(let draft, let sourceID, let existingRelocatedFrom, let relation):
                if sourceID != oldID,
                   let migratedOutcome = outcomes[sourceID],
                   case .relocated(let migrated) = migratedOutcome {
                    pendingRecoverableDraft = .valid(
                        draft: migrated,
                        sourceDocumentID: migrated.documentID,
                        relocatedFrom: migrated.relocatedFrom ?? sourceID,
                        diskRelation: relation
                    )
                    draftRecovery = Self.makeRecoveryState(
                        for: migrated,
                        relocatedFrom: migrated.relocatedFrom ?? sourceID,
                        diskRelation: relation
                    )
                } else if sourceID == oldID {
                    pendingRecoverableDraft = .valid(
                        draft: draft,
                        sourceDocumentID: oldID,
                        relocatedFrom: existingRelocatedFrom ?? oldID,
                        diskRelation: relation
                    )
                }
            case .invalid:
                break
            }

            let destinationOccupiedOrBlocked: Bool
            if storageIsBlocked {
                destinationOccupiedOrBlocked = true
            } else if case .some(.missing) = destinationLoadResult {
                destinationOccupiedOrBlocked = false
            } else {
                destinationOccupiedOrBlocked = true
            }

            if destinationOccupiedOrBlocked {
                requiresPriorDraftCheckBeforePersist = true
                let detail: String
                if case .blocked(let reason) = storageHealth {
                    detail = "File moved to \(newID.relativePath), but recovery storage is unavailable (\(reason))."
                } else if case .some(.loaded) = destinationLoadResult {
                    detail = "File moved to \(newID.relativePath), which also has a recovery copy. Both copies were kept safely — recover or discard the current copy first to review the other."
                } else {
                    detail = "File moved to \(newID.relativePath), which also has an unreadable recovery copy. Both recovery copies were kept safely."
                }
                showDraftError(detail)
                return false
            }

            requiresPriorDraftCheckBeforePersist = hadUnverifiedPriorDraftBeforeRename
            draftQueue.advanceVersion(to: destinationNextVersion > 0 ? destinationNextVersion - 1 : 0)
            return flushOK && applyRenamesError == nil
        }

        if case .blocked(let reason) = storageHealth {
            requiresPriorDraftCheckBeforePersist = true
            isEditable = true
            let detail = "File moved to \(newID.relativePath), but recovery storage is unavailable (\(reason)). Your edits stay in memory until recovery storage is available."
            showDraftError(detail)
            return false
        }

        switch destinationLoadResult ?? .missing {
        case .missing:
            if let applyRenamesError {
                requiresPriorDraftCheckBeforePersist = true
                isEditable = true
                let message = Self.userFacingDraftError(applyRenamesError, action: "move the recovery copy")
                showDraftError(message)
                return false
            }

            requiresPriorDraftCheckBeforePersist = false
            draftQueue.advanceVersion(to: destinationNextVersion > 0 ? destinationNextVersion - 1 : 0)
            isEditable = true

            if flushOK {
                lastDraftPersistenceError = nil
                if !hasUnsavedChanges && activeStatusBannerIsDraftError {
                    statusMessage = nil
                    activeStatusBannerIsDraftError = false
                }
            }

            if hasUnsavedChanges && flushOK {
                statusMessage = "File moved to \(newID.relativePath). Your unsaved edits were kept."
                activeStatusBannerIsDraftError = false
            }
            return flushOK

        case .loaded(let existingDestDraft):
            requiresPriorDraftCheckBeforePersist = true
            draftQueue.advanceVersion(to: existingDestDraft.version)

            if !hasUnsavedChanges && conflict == nil {
                applyDestinationRestoreState(
                    for: newID,
                    baseRevision: latestActive.baseRevision,
                    loadResult: .loaded(existingDestDraft),
                    isAfterRename: true
                )
                return true
            }

            let hasPreservedSourceDraft: Bool
            if let ownedVersion = preRenameOwnedDraftVersion, ownedVersion > 0 {
                if case .destinationAlreadyHasDraft = outcomeForOldID {
                    hasPreservedSourceDraft = true
                    ownedPreCollisionSourceDraft = (documentID: oldID, version: ownedVersion)
                } else if applyRenamesError != nil {
                    hasPreservedSourceDraft = true
                    ownedPreCollisionSourceDraft = (documentID: oldID, version: ownedVersion)
                } else {
                    hasPreservedSourceDraft = false
                }
            } else {
                hasPreservedSourceDraft = false
            }

            isEditable = true
            let message: String
            if hasPreservedSourceDraft {
                message = "File moved to \(newID.relativePath), which already has an earlier recovery copy. Both earlier copies are safe. \(Self.pausedDraftWarning)"
            } else {
                message = "File moved to \(newID.relativePath), which already has an earlier recovery copy. The earlier copy is safe. \(Self.pausedDraftWarning)"
            }
            showDraftError(message)
            return false

        case .invalid(let reason):
            requiresPriorDraftCheckBeforePersist = true

            if !hasUnsavedChanges && conflict == nil {
                applyDestinationRestoreState(
                    for: newID,
                    baseRevision: latestActive.baseRevision,
                    loadResult: .invalid(reason),
                    isAfterRename: true
                )
                return false
            }

            if let ownedVersion = preRenameOwnedDraftVersion, ownedVersion > 0 {
                ownedPreCollisionSourceDraft = (documentID: oldID, version: ownedVersion)
            }

            isEditable = true
            let message = "File moved to \(newID.relativePath), which has an unreadable recovery copy (\(Self.invalidDraftSummary(reason))). \(Self.pausedDraftWarning)"
            showDraftError(message)
            return false
        }
    }

    private func retargetPendingDraft(_ migrated: EditorDraft, from oldID: DocumentID) {
        guard case .valid(_, let sourceID, _, let relation) = pendingRecoverableDraft, sourceID == oldID else { return }
        let origin = migrated.relocatedFrom ?? oldID
        pendingRecoverableDraft = .valid(
            draft: migrated, sourceDocumentID: migrated.documentID, relocatedFrom: origin, diskRelation: relation
        )
        draftRecovery = Self.makeRecoveryState(for: migrated, relocatedFrom: origin, diskRelation: relation)
    }

    private func acceptRelocatedDraft(
        _ migrated: EditorDraft, from oldID: DocumentID, active: ActiveDocumentContext,
        owned: Bool, flushOK: Bool
    ) -> Bool {
        let newID = active.documentID
        draftQueue.advanceVersion(to: migrated.version)
        if pendingRecoverableDraft != nil {
            retargetPendingDraft(migrated, from: oldID)
            draftQueue.persistedVersion = nil
            isEditable = false
            return flushOK
        }

        if owned {
            // Verified relocation of this session's own draft (including swaps and chains).
            draftQueue.persistedVersion = migrated.version
            requiresPriorDraftCheckBeforePersist = false
            ownedPreCollisionSourceDraft = nil
            isEditable = true

            if !hasUnsavedChanges && conflict == nil {
                // User undid back to clean while rename was in flight: clean up our migrated draft.
                enqueueVerifiedDiscard(for: newID, upToVersion: migrated.version, generation: sessionGeneration)
            } else if hasUnsavedChanges {
                statusMessage = "File moved to \(newID.relativePath). Your unsaved edits were kept."
                activeStatusBannerIsDraftError = false
            }
            return true
        }

        // applyRenames relocated a hidden/unverified prior draft rather than our unpersisted
        // live edits. Keep the prior draft protected instead of adopting ownership.
        draftQueue.persistedVersion = nil
        requiresPriorDraftCheckBeforePersist = true
        if !hasUnsavedChanges && conflict == nil {
            applyDestinationRestoreState(
                for: newID,
                baseRevision: active.baseRevision,
                loadResult: .loaded(migrated),
                isAfterRename: true
            )
            return true
        }
        isEditable = true
        let message = "File moved to \(newID.relativePath), where an earlier recovery copy also exists. The earlier copy is safe. \(Self.pausedDraftWarning)"
        showDraftError(message)
        return false
    }

    // MARK: - Private Save Pipeline

    private func performSave(
        active: ActiveDocumentContext,
        expectedRevision: String,
        referenceEditorText: String,
        referenceRawData: Data,
        referenceProfile: SourceEncodingProfile,
        isConflictReviewSave: Bool
    ) async -> MarkdownEditorSaveOutcome {
        cancelAutosave()
        let myGeneration = sessionGeneration
        activeSaveID &+= 1
        let mySaveID = activeSaveID
        externalRefreshToken += 1

        let targetDocID = active.documentID
        let targetLibrary = active.library
        let capturedMaxBytes = maxEditableBytes
        let capturedSaveAction = saveAction
        let capturedDiskIO = diskIO

        saveState = .saving
        if !activeStatusBannerIsDraftError {
            statusMessage = nil
        }

        let saveTask = Task<MarkdownEditorSaveOutcome, Never> { @MainActor [weak self] in
            guard let self else {
                return .superseded
            }
            defer {
                if self.activeSaveID == mySaveID {
                    self.activeSaveTask = nil
                }
            }

            // Try to persist a recovery copy first. A direct save can still succeed
            // when recovery storage is unavailable.
            if self.pendingRecoverableDraft == nil
                && (self.needsDraftPersistence || self.draftQueue.hasWork) {
                _ = await self.flushDraft()
            }
            // Even a fully persisted draft can be closed before this task starts.
            guard self.sessionGeneration == myGeneration, self.activeDocument?.documentID == targetDocID else {
                return .superseded
            }

            let snapshotEditedText = self.text
            let draftVersionAtSaveStart = (self.pendingRecoverableDraft == nil && !self.requiresPriorDraftCheckBeforePersist)
                ? self.draftQueue.persistedVersion
                : nil
            self.inFlightSaveSnapshot = InFlightSaveSnapshot(
                saveID: mySaveID,
                generation: myGeneration,
                documentID: targetDocID,
                savedEditorText: snapshotEditedText,
                preSaveDraftVersion: draftVersionAtSaveStart
            )

            let diskSaveResult = await capturedDiskIO.encodeAndSave(
                library: targetLibrary,
                relativePath: targetDocID.relativePath,
                expectedRevision: expectedRevision,
                editedText: snapshotEditedText,
                referenceEditorText: referenceEditorText,
                referenceRawData: referenceRawData,
                referenceProfile: referenceProfile,
                maxBytes: capturedMaxBytes,
                saveAction: capturedSaveAction
            )

            if self.inFlightSaveSnapshot?.saveID == mySaveID {
                self.inFlightSaveSnapshot = nil
            }
            let extraUneditedDraftVersion = self.uneditedSaveDraftVersions.removeValue(forKey: mySaveID)

            let outcome = self.handleSaveCompletion(
                result: diskSaveResult,
                saveGeneration: myGeneration,
                targetDocumentID: targetDocID,
                draftVersionAtSaveStart: draftVersionAtSaveStart,
                extraUneditedDraftVersion: extraUneditedDraftVersion,
                isConflictReviewSave: isConflictReviewSave
            )

            if case .saved = outcome,
               self.sessionGeneration == myGeneration,
               self.activeDocument?.documentID == targetDocID,
               !self.hasUnsavedChanges,
               self.conflict == nil,
               self.pendingRecoverableDraft == nil,
               self.requiresPriorDraftCheckBeforePersist {
                await self.reconcilePriorDraftAfterSettledCleanState(
                    for: targetDocID,
                    generation: myGeneration
                )
            }

            return outcome
        }

        activeSaveTask = saveTask
        let outcome = await saveTask.value
        if activeSaveID == mySaveID {
            activeSaveTask = nil
        }
        return outcome
    }

    private func handleSaveCompletion(
        result: MarkdownEditorDiskSaveResult,
        saveGeneration: UInt64,
        targetDocumentID: DocumentID,
        draftVersionAtSaveStart: UInt64?,
        extraUneditedDraftVersion: UInt64?,
        isConflictReviewSave: Bool
    ) -> MarkdownEditorSaveOutcome {
        let isStillActiveDocument = (
            sessionGeneration == saveGeneration
                && activeDocument?.documentID == targetDocumentID
        )

        let restoreSavingStateIfSameGeneration: () -> Void = {
            if self.sessionGeneration == saveGeneration,
               self.activeDocument != nil,
               self.saveState.isSaving {
                self.saveState = self.conflict != nil ? .conflict : (self.hasUnsavedChanges ? .dirty : .clean)
            }
        }

        switch result {
        case .saved(let writeResult, let savedData, let savedEditorText, let savedProfile, let freshIdentity):
            guard isStillActiveDocument, var currentActive = activeDocument else {
                restoreSavingStateIfSameGeneration()
                // Stale UI callback: never mutate the newly opened document, and only clean up
                // the saved document's draft up to the unedited owned version captured for this save.
                let discardFloor = max(draftVersionAtSaveStart ?? 0, extraUneditedDraftVersion ?? 0)
                if discardFloor > 0 {
                    enqueueVerifiedDiscard(for: targetDocumentID, upToVersion: discardFloor, generation: saveGeneration)
                }
                onSaveCompleted?(
                    MarkdownEditorSaveCompletion(
                        documentID: targetDocumentID,
                        writeResult: writeResult,
                        savedData: savedData,
                        savedText: savedEditorText,
                        hasRemainingUnsavedChanges: false
                    )
                )
                return .superseded
            }

            externalRefreshToken += 1

            currentActive.baseRawData = savedData
            currentActive.baseRevision = writeResult.revision
            currentActive.baseEditorText = savedEditorText
            currentActive.encodingProfile = savedProfile
            if let freshIdentity {
                currentActive.baseFilesystemIdentity = freshIdentity
            }
            currentActive.relocatedFrom = nil
            activeDocument = currentActive

            isDiskFileMissing = false
            baseRevision = writeResult.revision
            encodingProfile = savedProfile
            comparedDiskState = nil
            comparedDiskRevision = nil
            conflict = nil

            let editedDuringSave = !SourceTextCodec.utf8BytesEqual(text, savedEditorText)

            draftQueue.cancelDebounce()

            if editedDuringSave {
                // Preserve real user edits typed while the asynchronous save was in flight.
                hasUnsavedChanges = true
                saveState = .dirty
                // The conflict may have blocked scheduling while a reviewed
                // save was in flight. Its newly committed revision is safe.
                if pendingAutosave == nil { scheduleAutosave() }
                draftQueue.markChanged()
                if pendingRecoverableDraft == nil {
                    enqueueCurrentDraftSave()
                }
            } else {
                hasUnsavedChanges = false
                draftQueue.markSettled()
                currentActive.draftCreatedAt = nil
                activeDocument = currentActive
                saveState = .saved(nowProvider())
                if pendingRecoverableDraft == nil && !requiresPriorDraftCheckBeforePersist {
                    let discardFloor = max(
                        max(draftVersionAtSaveStart ?? 0, extraUneditedDraftVersion ?? 0),
                        draftQueue.discardFloor
                    )
                    if discardFloor > 0 {
                        enqueueVerifiedDiscard(for: targetDocumentID, upToVersion: discardFloor, generation: saveGeneration)
                    }
                }
                if let preCollision = ownedPreCollisionSourceDraft,
                   preCollision.documentID != targetDocumentID {
                    ownedPreCollisionSourceDraft = nil
                    enqueueVerifiedDiscard(for: preCollision.documentID, upToVersion: preCollision.version, generation: saveGeneration)
                }
            }

            onSaveCompleted?(
                MarkdownEditorSaveCompletion(
                    documentID: targetDocumentID,
                    writeResult: writeResult,
                    savedData: savedData,
                    savedText: savedEditorText,
                    hasRemainingUnsavedChanges: editedDuringSave
                )
            )
            return .saved(writeResult)

        case .conflict(let writeConflict, let latestDiskRead):
            guard isStillActiveDocument else {
                restoreSavingStateIfSameGeneration()
                return .superseded
            }

            externalRefreshToken += 1
            if shouldEnqueueOutgoingDraft {
                draftQueue.cancelDebounce()
                enqueueCurrentDraftSave()
            }

            switch latestDiskRead {
            case .success(let disk):
                let reason = isConflictReviewSave
                    ? "The saved file changed again before we could save. Compare the latest version with your changes before saving."
                    : "The saved file changed while you were editing. Compare it with your changes before saving."
                comparedDiskState = disk
                comparedDiskRevision = disk.revision
                conflict = EditorConflictState(
                    diskText: disk.editorText,
                    diskRevisionLabel: Self.shortRevision(disk.revision),
                    diskModifiedAt: disk.modifiedAt,
                    reason: reason
                )
                saveState = .conflict
                if isConflictReviewSave {
                    statusMessage = "The saved file changed again before we could save. Compare the latest version with your changes before saving."
                    activeStatusBannerIsDraftError = false
                }
                return .conflict(currentDiskRevision: disk.revision)

            case .failure(let rejection):
                let message = "The file changed on disk and could not be reloaded (\(rejection.userFacingMessage)). We kept your changes."
                saveState = .failed(message)
                return .conflict(currentDiskRevision: writeConflict.currentRevision)
            }

        case .failed(let message):
            guard isStillActiveDocument else {
                restoreSavingStateIfSameGeneration()
                return .superseded
            }

            if shouldEnqueueOutgoingDraft {
                draftQueue.cancelDebounce()
                enqueueCurrentDraftSave()
            }
            settleRestoredBase()
            saveState = .failed(message)
            return .failed(message)
        }
    }

    // MARK: - Private Edit & Debounced Draft Queue Handling

    private func recordTextChange() {
        guard let active = activeDocument else { return }
        updateSelection(selection)

        localEditSequence += 1
        hasEditedSinceOpenOrRecovery = true
        let dirty = !SourceTextCodec.utf8BytesEqual(text, active.baseEditorText)
        hasUnsavedChanges = dirty
        scheduleAutosave()

        if !saveState.isSaving {
            if conflict != nil {
                saveState = .conflict
            } else {
                saveState = dirty ? .dirty : .clean
            }
        }

        if bufferNeedsRecovery {
            // A file can move before the debounced write. The relocation
            // cutoff applies to when the edits began, even with no draft yet.
            if active.draftCreatedAt == nil { activeDocument?.draftCreatedAt = nowProvider() }
            draftQueue.markChanged()
            if !isApplyingExternalRename {
                draftQueue.scheduleSave(for: self)
            }
        } else {
            settleRestoredBase()
        }
    }

    private func settleRestoredBase() {
        guard !bufferNeedsRecovery, var active = activeDocument else { return }
        draftQueue.cancelDebounce()
        draftQueue.markSettled()
        active.draftCreatedAt = nil
        activeDocument = active
        draftQueue.pruneQueuedSaves(for: active.documentID)
        if !isApplyingExternalRename, !requiresPriorDraftCheckBeforePersist,
           let version = draftQueue.persistedVersion {
            enqueueVerifiedDiscard(for: active.documentID, upToVersion: version, generation: sessionGeneration)
        }
    }

    private func clearDraftError() {
        lastDraftPersistenceError = nil
        if activeStatusBannerIsDraftError {
            statusMessage = nil
            activeStatusBannerIsDraftError = false
        }
    }

    private func showDraftError(_ message: String) {
        lastDraftPersistenceError = message
        statusMessage = message
        activeStatusBannerIsDraftError = true
    }

    /// True when an in-flight disk save for the current document has already persisted a pre-save
    /// draft and entered disk IO with the exact current editor text.
    private var isActiveBufferCoveredByInFlightSave: Bool {
        guard let active = activeDocument,
              let snapshot = inFlightSaveSnapshot,
              snapshot.generation == sessionGeneration,
              snapshot.documentID == active.documentID,
              let preSaveVersion = snapshot.preSaveDraftVersion,
              draftQueue.assignedVersion == preSaveVersion,
              draftQueue.persistedVersion == preSaveVersion,
              !draftQueue.hasQueuedSave(for: active.documentID) else {
            return false
        }
        return SourceTextCodec.utf8BytesEqual(text, snapshot.savedEditorText)
    }

    /// Undoing to the old base is still an edit if a different snapshot is
    /// about to replace it on disk, or the disk already differs in review.
    private var bufferNeedsRecovery: Bool {
        if hasUnsavedChanges || conflict != nil { return true }
        guard let snapshot = inFlightSaveSnapshot else { return false }
        return !SourceTextCodec.utf8BytesEqual(text, snapshot.savedEditorText)
    }

    /// True when the active document has unsaved edits whose current draft state is not yet
    /// durably persisted in `EditorDraftStore` (and not already covered by an in-flight disk save).
    private var needsDraftPersistence: Bool {
        guard activeDocument != nil,
              pendingRecoverableDraft == nil,
              bufferNeedsRecovery else {
            return false
        }
        if isActiveBufferCoveredByInFlightSave {
            return false
        }
        return draftQueue.needsPersistence
    }

    /// True when a new `.save` action needs to be enqueued for the current draft state.
    private var shouldEnqueueOutgoingDraft: Bool {
        guard needsDraftPersistence else {
            return false
        }
        guard let activeDocID = activeDocument?.documentID else {
            return false
        }
        return draftQueue.needsSave(for: activeDocID)
    }

    private func flushOutgoingDraftIfNeeded(
        expectedTransitionToken: UInt64,
        expectedGeneration: UInt64
    ) async -> OutgoingDraftFlushResult {
        await flushAutosave()
        guard openTransitionToken == expectedTransitionToken, sessionGeneration == expectedGeneration else {
            return .superseded(flushed: !needsDraftPersistence)
        }
        draftQueue.cancelDebounce()

        while shouldEnqueueOutgoingDraft || draftQueue.hasWork {
            let sequenceBeforeDrain = draftQueue.sequence
            if shouldEnqueueOutgoingDraft {
                enqueueCurrentDraftSave()
            } else {
                draftQueue.cancelDebounce()
            }

            let drainedCleanly = await draftQueue.drain(for: self)
            guard openTransitionToken == expectedTransitionToken,
                  sessionGeneration == expectedGeneration else {
                return .superseded(flushed: drainedCleanly)
            }
            if !drainedCleanly {
                return .failed
            }
            if shouldEnqueueOutgoingDraft && draftQueue.sequence == sequenceBeforeDrain {
                return .failed
            }
        }

        return .flushed
    }

    private func waitForInFlightSave() async {
        var lastAwaitedSaveID: UInt64?
        while let inFlightSave = activeSaveTask {
            let currentID = activeSaveID
            if lastAwaitedSaveID == currentID {
                break
            }
            lastAwaitedSaveID = currentID
            beforeSaveWaitForTesting?()
            _ = await inFlightSave.value
        }
    }

    private func waitForInFlightRename() async {
        var lastAwaitedRenameID: UInt64?
        while let inFlightRename = activeRenameTask {
            let currentID = activeRenameID
            if lastAwaitedRenameID == currentID {
                break
            }
            lastAwaitedRenameID = currentID
            _ = await inFlightRename.value
        }
    }

    private func waitForInFlightSaveAndRename() async {
        var lastAwaitedSaveID: UInt64?
        var lastAwaitedRenameID: UInt64?
        while activeSaveTask != nil || activeRenameTask != nil {
            var awaitedAny = false
            if let inFlightRename = activeRenameTask {
                let currentID = activeRenameID
                if lastAwaitedRenameID != currentID {
                    lastAwaitedRenameID = currentID
                    awaitedAny = true
                    _ = await inFlightRename.value
                }
            }
            if let inFlightSave = activeSaveTask {
                let currentID = activeSaveID
                if lastAwaitedSaveID != currentID {
                    lastAwaitedSaveID = currentID
                    awaitedAny = true
                    _ = await inFlightSave.value
                }
            }
            if !awaitedAny {
                break
            }
        }
    }

    private func enqueueCurrentDraftSave() {
        guard !isApplyingExternalRename,
              var active = activeDocument,
              pendingRecoverableDraft == nil else {
            return
        }

        let now = nowProvider()
        if active.draftCreatedAt == nil {
            active.draftCreatedAt = now
            activeDocument = active
        }

        let nextVersion = draftQueue.reserveVersion()

        var draft = EditorDraft(
            documentID: active.documentID,
            baseRawData: active.baseRawData,
            baseRevision: active.baseRevision,
            encodingProfile: active.encodingProfile,
            editedText: text,
            selection: selection,
            version: nextVersion,
            createdAt: active.draftCreatedAt ?? now,
            updatedAt: now,
            baseFilesystemIdentity: active.baseFilesystemIdentity,
            relocatedFrom: active.relocatedFrom,
            schemaVersion: EditorDraft.currentSchemaVersion
        )

        if let operationID = active.followedMove { draft.markFollowedMove(operationID) }
        draftQueue.enqueue(
            .save(
                draft: draft,
                generation: sessionGeneration,
                draftSequence: draftQueue.sequence,
                requiresPriorDraftCheck: requiresPriorDraftCheckBeforePersist
            ),
            for: self
        )
    }

    private func enqueueVerifiedDiscard(for documentID: DocumentID, upToVersion: UInt64, generation: UInt64) {
        draftQueue.enqueue(
            .discard(
                documentID: documentID,
                upToVersion: upToVersion,
                generation: generation
            ),
            for: self
        )
    }

    private func executeDraftAction(_ action: DraftQueueAction) async {
        switch action {
        case .save(let draft, let generation, let draftSequence, let actionRequiresPriorDraftCheck):
            let wasCurrentAtStart = (generation == sessionGeneration && activeDocument?.documentID == draft.documentID)
            let needsPriorDraftCheck = actionRequiresPriorDraftCheck
                || (wasCurrentAtStart && requiresPriorDraftCheckBeforePersist)
            if needsPriorDraftCheck {
                let currentHealth = await draftStorageInspector.inspect(
                    draftsDirectoryURL: draftStore.draftsDirectoryURL
                )
                if case .blocked(let detail) = currentHealth {
                    // Fail closed immediately without calling draftStore.save so a permission
                    // change between inspect and save can never overwrite a hidden prior draft.
                    draftQueue.recordFailure()
                    if generation == sessionGeneration && activeDocument?.documentID == draft.documentID {
                        draftQueue.allowRetry(for: draft.documentID, sequence: draftSequence)
                        let message = "Could not save a recovery copy (\(detail)). Your edits stay in memory until recovery storage is available."
                        showDraftError(message)
                    }
                    return
                }
            }
            do {
                let ownedVersion = wasCurrentAtStart && !requiresPriorDraftCheckBeforePersist ? draftQueue.persistedVersion : nil
                let outcome = try await draftStore.saveEditorDraft(draft, ownedVersion: ownedVersion)
                let isCurrent = (generation == sessionGeneration && activeDocument?.documentID == draft.documentID)
                switch outcome {
                case .saved(let savedDraft):
                    if isCurrent {
                        requiresPriorDraftCheckBeforePersist = false
                        draftQueue.persistedVersion = max(draftQueue.persistedVersion ?? 0, savedDraft.version)
                        draftQueue.advanceVersion(to: savedDraft.version)
                        if let snapshot = inFlightSaveSnapshot,
                           snapshot.generation == generation,
                           snapshot.documentID == savedDraft.documentID,
                           SourceTextCodec.utf8BytesEqual(savedDraft.editedText, snapshot.savedEditorText) {
                            uneditedSaveDraftVersions[snapshot.saveID] = max(
                                uneditedSaveDraftVersions[snapshot.saveID] ?? 0,
                                savedDraft.version
                            )
                        }
                        if bufferNeedsRecovery {
                            draftQueue.markPersisted(draftSequence)
                        } else if conflict == nil && pendingRecoverableDraft == nil && !requiresPriorDraftCheckBeforePersist {
                            // User undid back to clean while our own verified save was in flight:
                            // clean up only the version we just persisted.
                            enqueueVerifiedDiscard(for: savedDraft.documentID, upToVersion: savedDraft.version, generation: generation)
                        }
                        clearDraftError()
                    }
                case .ignoredStale(let currentVersion):
                    if isCurrent {
                        // A higher floor is not permission to overwrite its owner on retry.
                        requiresPriorDraftCheckBeforePersist = true
                        draftQueue.persistedVersion = nil
                        draftQueue.advanceVersion(to: currentVersion)
                        draftQueue.allowRetry(for: draft.documentID, sequence: draftSequence)
                        if bufferNeedsRecovery, draftSequence == draftQueue.sequence {
                            draftQueue.recordFailure()
                            let message = "“\(draft.documentID.relativePath)” already has a recovery copy. \(Self.pausedDraftWarning)"
                            showDraftError(message)
                        }
                    }
                }
            } catch {
                draftQueue.recordFailure()
                if generation == sessionGeneration && activeDocument?.documentID == draft.documentID {
                    draftQueue.allowRetry(for: draft.documentID, sequence: draftSequence)
                    // A storage outage can hide a draft even after a clean open.
                    if draftQueue.persistedVersion == nil {
                        requiresPriorDraftCheckBeforePersist = true
                    }
                    let message = Self.userFacingDraftError(error, action: "save a recovery copy")
                    showDraftError(message)
                }
            }

        case .discard(let targetDocID, let upToVersion, let generation):
            let isCurrent = (generation == sessionGeneration && activeDocument?.documentID == targetDocID)
            if isCurrent && (requiresPriorDraftCheckBeforePersist || pendingRecoverableDraft != nil) {
                return
            }
            do {
                _ = try await draftStore.discard(for: targetDocID, upToVersion: upToVersion)
                if generation == sessionGeneration && activeDocument?.documentID == targetDocID {
                    if (draftQueue.persistedVersion ?? 0) <= upToVersion {
                        draftQueue.persistedVersion = nil
                    }
                    if !hasUnsavedChanges && !requiresPriorDraftCheckBeforePersist {
                        clearDraftError()
                    }
                }
            } catch {
                draftQueue.recordFailure()
                if generation == sessionGeneration && activeDocument?.documentID == targetDocID {
                    let message = Self.userFacingDraftError(error, action: "remove the recovery copy")
                    showDraftError(message)
                }
            }
        }
    }

    private func resumeDeferredDraftWorkAfterRename() {
        if pendingAutosave == nil, hasUnsavedChanges { scheduleAutosave() }
        guard !isApplyingExternalRename,
              pendingRecoverableDraft == nil,
              !requiresPriorDraftCheckBeforePersist,
              bufferNeedsRecovery,
              shouldEnqueueOutgoingDraft else {
            return
        }
        draftQueue.scheduleSave(for: self)
    }

    private func reconcilePriorDraftAfterSettledCleanState(
        for targetDocID: DocumentID,
        generation: UInt64
    ) async {
        guard sessionGeneration == generation,
              let initialActive = activeDocument,
              initialActive.documentID == targetDocID,
              !hasUnsavedChanges,
              conflict == nil,
              pendingRecoverableDraft == nil,
              requiresPriorDraftCheckBeforePersist else {
            return
        }

        let storageHealth = await draftStorageInspector.inspect(
            draftsDirectoryURL: draftStore.draftsDirectoryURL
        )
        let (loadResult, nextVersion) = await draftStore.inspectDraftSlot(targetDocID)

        guard sessionGeneration == generation,
              let currentActive = activeDocument,
              currentActive.documentID == targetDocID,
              !hasUnsavedChanges,
              conflict == nil,
              pendingRecoverableDraft == nil,
              requiresPriorDraftCheckBeforePersist else {
            return
        }

        if case .blocked = storageHealth {
            return
        }

        switch loadResult {
        case .missing:
            draftQueue.advanceVersion(to: nextVersion - 1)
            requiresPriorDraftCheckBeforePersist = false
            clearDraftError()
        case .loaded, .invalid:
            applyDestinationRestoreState(
                for: targetDocID,
                baseRevision: currentActive.baseRevision,
                loadResult: loadResult,
                isAfterRename: false
            )
        }
    }

    private func applyDestinationRestoreState(
        for targetDocID: DocumentID,
        baseRevision currentBaseRevision: String,
        loadResult: EditorDraftLoadResult,
        isAfterRename: Bool
    ) {
        switch loadResult {
        case .loaded(let existingDraft):
            let diskRelation: EditorDraftDiskRelation = (existingDraft.baseRevision == currentBaseRevision)
                ? .matchesBase
                : .externallyModified(currentDiskRevision: currentBaseRevision)
            pendingRecoverableDraft = .valid(
                draft: existingDraft,
                sourceDocumentID: targetDocID,
                relocatedFrom: existingDraft.relocatedFrom,
                diskRelation: diskRelation
            )
            draftRecovery = Self.makeRecoveryState(
                for: existingDraft,
                relocatedFrom: existingDraft.relocatedFrom,
                diskRelation: diskRelation
            )
            isEditable = false
            draftQueue.advanceVersion(to: existingDraft.version)
            draftQueue.persistedVersion = nil
            requiresPriorDraftCheckBeforePersist = true
            lastDraftPersistenceError = nil
            statusMessage = isAfterRename
                ? "File moved to \(targetDocID.relativePath), which already has a recovery copy. Restore or discard it before editing."
                : "An earlier recovery copy for “\(targetDocID.relativePath)” is available. Restore or discard it before editing."
            activeStatusBannerIsDraftError = false

        case .invalid(let reason):
            pendingRecoverableDraft = .invalid(
                sourceDocumentID: targetDocID
            )
            draftRecovery = EditorDraftRecoveryState(
                summary: Self.invalidDraftSummary(reason),
                draftSavedAt: nil,
                canRecover: false,
                canDiscard: reason != .ambiguousDocument
            )
            isEditable = false
            draftQueue.persistedVersion = nil
            requiresPriorDraftCheckBeforePersist = true
            lastDraftPersistenceError = nil
            statusMessage = isAfterRename && reason != .ambiguousDocument
                ? "File moved to \(targetDocID.relativePath), which has an unreadable recovery copy. Discard it before editing."
                : Self.invalidDraftSummary(reason)
            activeStatusBannerIsDraftError = false

        case .missing:
            break
        }
    }

    // MARK: - Private State & Validation Helpers

    private func advanceGenerationAndResetActiveState(clearStatusMessage: Bool) -> UInt64 {
        cancelAutosave()
        draftQueue.cancelDebounce()

        sessionGeneration += 1
        externalRefreshToken += 1

        activeDocument = nil
        comparedDiskState = nil
        pendingRecoverableDraft = nil
        inFlightSaveSnapshot = nil

        documentID = nil
        baseRevision = nil
        comparedDiskRevision = nil
        encodingProfile = nil
        isDiskFileMissing = false
        isEditable = false
        hasUnsavedChanges = false
        localEditSequence = 0
        draftQueue.resetDocument()
        draftRecovery = nil
        conflict = nil
        saveState = .clean
        requiresPriorDraftCheckBeforePersist = false
        ownedPreCollisionSourceDraft = nil
        if clearStatusMessage {
            lastDraftPersistenceError = nil
            statusMessage = nil
            activeStatusBannerIsDraftError = false
        }

        applyProgrammaticTextAndSelection(
            text: "",
            selection: EditorSelection(),
            resetUndo: true
        )

        return sessionGeneration
    }

    private func applyProgrammaticTextAndSelection(
        text newText: String,
        selection newSelection: EditorSelection,
        resetUndo: Bool
    ) {
        text = newText
        onBufferChange?(.replacement)
        selection = Self.clampSelection(newSelection, in: newText)
        if resetUndo {
            undoResetRevision += 1
        }
    }

    private func validateLoadedDocument(
        _ document: LoadedDocument,
        in library: LibraryRecord
    ) -> MarkdownEditorOpenRejection? {
        if document.format != .markdown {
            return .unsupportedFormat(document.format)
        }
        if document.id.libraryID != library.id {
            return .libraryMismatch
        }
        if document.isTruncatedExcerpt {
            return .truncatedExcerpt
        }
        if let fallback = document.fallbackReason {
            return .documentFallback(fallback)
        }
        if document.fileSizeBytes > Int64(maxEditableBytes) {
            return .fileTooLarge(actualBytes: document.fileSizeBytes, limitBytes: maxEditableBytes)
        }
        if case .failure(let pathRejection) = MarkdownEditorDiskIO.validateRelativeMarkdownPath(document.id.relativePath) {
            return pathRejection
        }
        return nil
    }

    private func applyRestoreOutcome(
        _ outcome: EditorDraftRestoreOutcome,
        storageHealth: DraftStorageHealth,
        invalidRecordSourceID: DocumentID
    ) -> Bool {
        switch outcome {
        case .none:
            pendingRecoverableDraft = nil
            draftRecovery = nil
            if case .blocked(let detail) = storageHealth {
                let message = "Could not access recovery storage (\(detail)). Edits stay in memory until recovery storage is available."
                showDraftError(message)
            }
            return false

        case .found(let draft, let diskRelation):
            pendingRecoverableDraft = .valid(
                draft: draft,
                sourceDocumentID: draft.documentID,
                relocatedFrom: draft.relocatedFrom,
                diskRelation: diskRelation
            )
            draftRecovery = Self.makeRecoveryState(
                for: draft,
                relocatedFrom: draft.relocatedFrom,
                diskRelation: diskRelation
            )
            if case .blocked(let detail) = storageHealth {
                let message = "Could not verify recovery storage (\(detail))."
                showDraftError(message)
            }
            return true

        case .foundRenamed(let draft, let fromID, let diskRelation):
            pendingRecoverableDraft = .valid(
                draft: draft,
                sourceDocumentID: fromID,
                relocatedFrom: fromID,
                diskRelation: diskRelation
            )
            draftRecovery = Self.makeRecoveryState(
                for: draft,
                relocatedFrom: fromID,
                diskRelation: diskRelation
            )
            if case .blocked(let detail) = storageHealth {
                let message = "Could not verify recovery storage (\(detail))."
                showDraftError(message)
            }
            return true

        case .invalidRecord(let reason):
            if case .blocked(let detail) = storageHealth {
                pendingRecoverableDraft = nil
                draftRecovery = nil
                let message = "Could not access recovery storage (\(detail)). Edits stay in memory until recovery storage is available."
                showDraftError(message)
                return false
            }

            pendingRecoverableDraft = .invalid(
                sourceDocumentID: invalidRecordSourceID
            )
            draftRecovery = EditorDraftRecoveryState(
                summary: Self.invalidDraftSummary(reason),
                draftSavedAt: nil,
                canRecover: false,
                canDiscard: reason != .ambiguousDocument
            )
            return true
        }
    }

    private func pendingRecoveryEditBlockedMessage(for pending: PendingRecoverableDraft) -> String? {
        if draftRecovery?.canDiscard == false { return nil }
        switch pending {
        case .valid:
            return "Restore or discard your unsaved changes before editing this document."
        case .invalid:
            return "Discard the unreadable recovery copy before editing this document."
        }
    }

    private static func makeRecoveryState(
        for draft: EditorDraft,
        relocatedFrom: DocumentID?,
        diskRelation: EditorDraftDiskRelation
    ) -> EditorDraftRecoveryState {
        let baseSummary: String
        if let relocatedFrom {
            baseSummary = "You have unsaved changes from “\(relocatedFrom.relativePath)”."
        } else {
            baseSummary = "You have unsaved changes from an earlier edit."
        }

        let summary: String
        switch diskRelation {
        case .matchesBase:
            summary = baseSummary
        case .externallyModified:
            summary = "\(baseSummary) The file also changed on disk. Restore your changes to compare both versions."
        case .missingOnDisk:
            summary = "\(baseSummary) The file is no longer on disk."
        }

        return EditorDraftRecoveryState(
            summary: summary,
            draftSavedAt: draft.updatedAt,
            canRecover: true,
            canDiscard: true
        )
    }

    private static func invalidDraftSummary(_ reason: EditorDraftInvalidReason) -> String {
        switch reason {
        case .nonRegularFile:
            return "A recovery copy could not be loaded because it is not a regular file."
        case .fileTooLarge:
            return "A recovery copy exceeded the safe recovery size limit and cannot be loaded."
        case .unsupportedSchemaVersion:
            return "A recovery copy uses a newer format and cannot be recovered in this version."
        case .unreadableFile(let detail):
            return "A recovery copy could not be read (\(detail)). Discard it before editing, or restore access and reopen."
        case .ambiguousDocument:
            return "We can’t match a recovery copy to this file safely. Back up ~/Library/Application Support/\(WorkspaceLocation.relativePath)/Drafts before contacting support."
        case .corruptedJSON, .invalidDocumentID, .documentIDMismatch, .invalidVersion, .baseRevisionMismatch, .invalidBaseUTF8:
            return "A recovery copy was corrupted and could not be recovered. You can discard it safely."
        }
    }

    private static func userFacingDraftError(_ error: Error, action: String) -> String {
        if let draftError = error as? EditorDraftStoreError {
            switch draftError {
            case .invalidDraft:
                return "Could not \(action): recovery data failed integrity validation."
            case .unsafeStorageDirectory:
                return "Could not \(action): recovery storage directory is not a safe directory."
            case .unsafeTargetFile:
                return "Could not \(action): recovery file is not a regular file."
            case .persistenceFailed(_, let detail):
                return "Could not \(action) (\(detail))."
            }
        }
        return "Could not \(action): \(error.localizedDescription)"
    }

    private static func fallbackTitle(for documentID: DocumentID) -> String {
        let baseName = (documentID.fileName as NSString).deletingPathExtension
        return baseName.isEmpty ? documentID.fileName : baseName
    }

    private static func shortRevision(_ revision: String) -> String {
        String(revision.prefix(8))
    }

    private static func clampSelection(_ selection: EditorSelection, in text: String) -> EditorSelection {
        selection.clamped(to: text)
    }

    // MARK: - Draft persistence

    /// Serializes writes and tracks retries across reentrant flushes.
    /// The session validates document ownership after each storage await.
    @MainActor
    private final class DraftPersistenceQueue {
        private(set) var sequence: UInt64 = 0
        private var enqueued: UInt64 = 0
        private var persisted: UInt64 = 0
        private(set) var assignedVersion: UInt64 = 0
        var persistedVersion: UInt64?
        private var deadline: ContinuousClock.Instant?
        private var debounceToken: UInt64 = 0
        private var debounceTask: Task<Void, Never>?
        private var pending: [DraftQueueAction] = []
        private var runCounter: UInt64 = 0
        private var activeRunID: UInt64?
        private var task: Task<Void, Never>?
        private var runHadFailure = false
        private var failureCount: UInt64 = 0

        var isRunning: Bool { task != nil }
        var hasWork: Bool { isRunning || !pending.isEmpty }
        var needsPersistence: Bool { persisted < sequence || persistedVersion == nil }
        var discardFloor: UInt64 { persistedVersion ?? 0 }

        func resetDocument(assignedVersion: UInt64 = 0) {
            sequence = 0
            enqueued = 0
            persisted = 0
            self.assignedVersion = assignedVersion
            persistedVersion = nil
        }

        func advanceVersion(to version: UInt64) {
            assignedVersion = max(assignedVersion, version)
        }

        func reserveVersion() -> UInt64 {
            if assignedVersion < UInt64.max { assignedVersion += 1 }
            return assignedVersion
        }

        func markChanged() {
            sequence += 1
        }

        func invalidatePersistence() {
            persistedVersion = nil
            markChanged()
            enqueued = persisted
        }

        func needsSave(for documentID: DocumentID) -> Bool {
            enqueued < sequence || (!isRunning && !hasQueuedSave(for: documentID))
        }

        func markPersisted(_ savedSequence: UInt64) {
            persisted = max(persisted, savedSequence)
        }

        func allowRetry(for documentID: DocumentID, sequence failedSequence: UInt64) {
            if !hasQueuedSave(for: documentID), enqueued == failedSequence {
                enqueued = persisted
            }
        }

        func recordFailure() {
            runHadFailure = true
            failureCount &+= 1
        }

        func markSettled() {
            sequence += 1
            enqueued = sequence
            persisted = sequence
        }

        func scheduleSave(for session: MarkdownEditorSession) {
            // Continuous typing must not postpone recovery indefinitely.
            let deadline = self.deadline ?? ContinuousClock.now.advanced(by: .seconds(3))
            cancelDebounce()
            guard !session.isApplyingExternalRename else { return }
            let scheduledGeneration = session.sessionGeneration
            let myDebounceToken = debounceToken
            self.deadline = deadline
            let wake = min(deadline, ContinuousClock.now.advanced(by: .nanoseconds(Int64(clamping: session.draftDebounceNanoseconds))))

            debounceTask = Task { @MainActor [weak self, weak session] in
                do {
                    try await Task.sleep(until: wake, clock: .continuous)
                } catch {
                    return
                }
                guard let self, let session,
                      !Task.isCancelled,
                      !session.isApplyingExternalRename,
                      self.debounceToken == myDebounceToken,
                      session.sessionGeneration == scheduledGeneration,
                      session.shouldEnqueueOutgoingDraft else {
                    return
                }
                self.debounceTask = nil
                self.deadline = nil
                session.enqueueCurrentDraftSave()
            }
        }

        func cancelDebounce() {
            deadline = nil
            debounceToken &+= 1
            debounceTask?.cancel()
            debounceTask = nil
        }

        func enqueue(_ action: DraftQueueAction, for session: MarkdownEditorSession) {
            switch action {
            case .save(let incomingDraft, let incomingGeneration, let incomingSequence, let incomingRequiresCheck):
                enqueued = max(enqueued, incomingSequence)
                if let lastIndex = pending.indices.last,
                   case .save(let queuedDraft, _, _, let queuedRequiresCheck) = pending[lastIndex],
                   queuedDraft.documentID == incomingDraft.documentID {
                    // Coalesce consecutive queued saves for the same document to bound IO work.
                    pending[lastIndex] = .save(
                        draft: incomingDraft,
                        generation: incomingGeneration,
                        draftSequence: incomingSequence,
                        requiresPriorDraftCheck: queuedRequiresCheck || incomingRequiresCheck
                    )
                } else {
                    pending.append(action)
                }

            case .discard(let targetDocID, let upToVersion, let generation):
                // Prune queued (not yet started) saves for this document that this discard supersedes.
                pruneQueuedSaves(for: targetDocID, through: upToVersion)
                if let lastIndex = pending.indices.last,
                   case .discard(let queuedDocID, let queuedUpTo, let queuedGeneration) = pending[lastIndex],
                   queuedDocID == targetDocID {
                    pending[lastIndex] = .discard(
                        documentID: targetDocID,
                        upToVersion: max(upToVersion, queuedUpTo),
                        generation: max(queuedGeneration, generation)
                    )
                } else {
                    pending.append(action)
                }
            }

            startIfNeeded(for: session)
        }

        private func startIfNeeded(for session: MarkdownEditorSession) {
            guard task == nil, !pending.isEmpty else { return }
            runCounter &+= 1
            let myRunID = runCounter
            activeRunID = myRunID
            runHadFailure = false

            task = Task { @MainActor [weak self, weak session] in
                guard let self, let session else { return }
                defer {
                    if self.activeRunID == myRunID {
                        self.activeRunID = nil
                        self.task = nil
                    }
                }
                while !self.pending.isEmpty {
                    let action = self.pending.removeFirst()
                    await session.executeDraftAction(action)
                }
            }
        }

        func drain(for session: MarkdownEditorSession) async -> Bool {
            if task == nil && !pending.isEmpty {
                startIfNeeded(for: session)
            }
            guard task != nil else {
                return true
            }

            let failuresBefore = failureCount
            var sawFailureInRun = false
            var lastAwaitedRunID: UInt64?

            while let running = task, let runID = activeRunID {
                if lastAwaitedRunID == runID {
                    break
                }
                lastAwaitedRunID = runID
                if runHadFailure {
                    sawFailureInRun = true
                }
                await running.value
                if runHadFailure {
                    sawFailureInRun = true
                }
            }

            return !sawFailureInRun && failureCount == failuresBefore
        }

        func hasQueuedSave(for documentID: DocumentID) -> Bool {
            pending.contains { action in
                if case .save(let draft, _, _, _) = action {
                    return draft.documentID == documentID
                }
                return false
            }
        }

        @discardableResult
        func pruneQueuedSaves(for documentID: DocumentID, through version: UInt64 = .max) -> Bool {
            let beforeCount = pending.count
            pending.removeAll { action in
                if case .save(let draft, _, _, _) = action {
                    return draft.documentID == documentID && draft.version <= version
                }
                return false
            }
            return pending.count != beforeCount
        }

        func pruneQueuedDraftActions(for documentID: DocumentID) {
            pending.removeAll { action in
                switch action {
                case .save(let draft, _, _, _):
                    return draft.documentID == documentID
                case .discard(let targetDocID, _, _):
                    return targetDocID == documentID
                }
            }
        }
    }
}

/// Keep each ownership check and its mutation in one turn of the store actor.
private extension EditorDraftStore {
    /// An unreadable copy can belong to either end of an explicit rename.
    /// Resolve its discard target in the same store turn as the lookup.
    func editorRestoreOutcome(
        for id: DocumentID, revision: String?, identity: FilesystemIdentity?,
        renamedFrom: DocumentID?, library: LibraryRecord
    ) -> (EditorDraftRestoreOutcome, DocumentID, UInt64) {
        let outcome = restoreOutcome(
            for: id, currentDiskRevision: revision, currentFilesystemIdentity: identity,
            renamedFrom: renamedFrom, library: library
        )
        if case .invalidRecord = outcome, let renamedFrom, renamedFrom != id,
           case .missing = loadResult(for: id) {
            return (outcome, renamedFrom, nextVersion(for: id))
        }
        return (outcome, id, nextVersion(for: id))
    }

    /// Check the offered copy and relocate in one store turn. A changed copy
    /// needs a new decision even if its edited text matches the old base.
    func recoverPresentedDraft(_ offered: EditorDraft, to target: DocumentID, updatedAt: Date) throws -> EditorDraftRelocateOutcome? {
        switch loadResult(for: offered.documentID) {
        case .loaded(let current):
            guard matchesPresentation(current, offered) else { return nil }
            if offered.documentID == target { return .relocated(current) }
            return try relocateDraft(from: offered.documentID, to: target, updatedAt: updatedAt)
        case .invalid, .missing:
            return nil
        }
    }

    private func matchesPresentation(_ current: EditorDraft, _ offered: EditorDraft) -> Bool {
        current == offered && SourceTextCodec.utf8BytesEqual(current.editedText, offered.editedText)
    }

    func discardPresentedDraft(for id: DocumentID, offered: EditorDraft?) throws -> EditorDraftDiscardOutcome {
        switch loadResult(for: id) {
        case .loaded(let current):
            guard let offered, matchesPresentation(current, offered) else {
                return .ignoredStale(currentVersion: current.version)
            }
        case .invalid:
            if let offered { return .ignoredStale(currentVersion: offered.version) }
        case .missing:
            return .notFound
        }
        return try discard(for: id, upToVersion: offered?.version)
    }

    func renameEditorDrafts(
        _ renames: [DocumentID: DocumentID], operationID: UUID?, partial: Bool, activeID: DocumentID?, ownedVersion: UInt64?, updatedAt: Date
    ) throws -> (outcomes: [DocumentID: EditorDraftRelocateOutcome], verifiedVersion: UInt64?) {
        let verifiedVersion: UInt64?
        if let activeID, renames[activeID] != nil, let ownedVersion,
           case .loaded(let source) = loadResult(for: activeID), source.version == ownedVersion {
            verifiedVersion = ownedVersion
        } else {
            verifiedVersion = nil
        }
        return try (applyRenames(renames, operationID: operationID, partial: partial, updatedAt: updatedAt), verifiedVersion)
    }

    func inspectDraftSlot(_ id: DocumentID) -> (record: EditorDraftLoadResult, nextVersion: UInt64) {
        let record = loadResult(for: id)
        if case .missing = record { return (record, nextVersion(for: id)) }
        return (record, 0)
    }
}
