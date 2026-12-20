import Darwin
import Foundation
import NeonInkCore
import Observation
import SwiftUI

/// Lean `@MainActor @Observable` session controller for Neon Ink's M4 Markdown source editor.
///
/// Designed to be owned by `AppStore` and bound directly to `EditorPane`:
/// - Keeps all bounded disk reads, `SourceTextCodec` decode/encode work, SHA-256 hashing,
///   draft persistence, and `HumanMarkdownSaveService.save` off `MainActor`.
/// - Debounces and sequences draft writes to `EditorDraftStore`, guaranteeing a full flush
///   on document switch, close, return to reader, and app quit.
/// - Preserves exact bytes (UTF-8 BOM, CRLF/LF/CR/mixed endings, trailing newline, untouched lines),
///   concurrent user edits made during asynchronous saving, and both versions on disk conflict.
/// - Reauthorizes live library registration from persisted state via `PersistenceStore`
///   without requiring an MCP grant or enqueueing automatic MCP Inbox entries.
@MainActor
@Observable
public final class MarkdownEditorSession {
    public static let defaultDraftDebounceNanoseconds: UInt64 = 300_000_000 // 300 ms
    public static let defaultMaxEditableBytes: Int = DocumentLoader.defaultMaxRenderBytes

    // MARK: - Observable State

    /// Currently open Markdown document identifier, or `nil` when no document is open.
    public private(set) var documentID: DocumentID?

    /// Whether an editable Markdown document is currently loaded in the session.
    public var isOpen: Bool {
        documentID != nil
    }

    /// LF-normalized Markdown source text bound to `EditorPane`.
    public var text: String = "" {
        didSet {
            guard !isApplyingProgrammaticState else { return }
            handleUserTextChange(previousText: oldValue)
        }
    }

    /// UTF-16 selection range in `text`, bound to `EditorPane`.
    public var selection: EditorSelection = EditorSelection() {
        didSet {
            guard !isApplyingProgrammaticState else { return }
            handleUserSelectionChange(previousSelection: oldValue)
        }
    }

    /// Save lifecycle state surfaced to `EditorPane`.
    public private(set) var saveState: EditorSaveState = .clean

    /// Recoverable draft banner state surfaced to `EditorPane`.
    public private(set) var draftRecovery: EditorDraftRecoveryState?

    /// Active side-by-side disk conflict context surfaced to `EditorPane`.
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

    public var hasActiveConflict: Bool {
        conflict != nil
    }

    /// True when the app should await `prepareForQuit()` before terminating.
    public var needsFlushBeforeQuit: Bool {
        needsDraftPersistence
            || isDraftQueueRunning
            || !pendingDraftActions.isEmpty
            || activeSaveTask != nil
            || activeRenameTask != nil
    }

    // MARK: - Integration Callbacks (AppStore Hooks)

    /// Invoked on `MainActor` after a human save commits atomically to disk.
    @ObservationIgnored public var onSaveCompleted: ((MarkdownEditorSaveCompletion) -> Void)?

    /// Invoked on `MainActor` after flushing pending draft state when returning to the rendered reader.
    @ObservationIgnored public var onReturnToReader: ((MarkdownEditorReturnToReaderRequest) -> Void)?

    // MARK: - EditorPane Bindings & Presentation Projection

    public var textBinding: Binding<String> {
        Binding(
            get: { self.text },
            set: { self.updateText($0) }
        )
    }

    public var selectionBinding: Binding<EditorSelection> {
        Binding(
            get: { self.selection },
            set: { self.updateSelection($0) }
        )
    }

    /// Current `EditorPaneState` snapshot for binding directly to `EditorPane`.
    public var paneState: EditorPaneState {
        guard let active = activeDocument else {
            return EditorPaneState(
                documentID: "",
                documentTitle: "",
                relativePath: nil,
                isEditable: false,
                saveState: .clean,
                canSave: false,
                canReturnToReader: false,
                draftRecovery: nil,
                conflict: nil,
                lineEndingDisplayLabel: nil,
                statusMessage: statusMessage,
                undoResetRevision: undoResetRevision
            )
        }

        return EditorPaneState(
            documentID: Self.paneDocumentKey(for: active.documentID),
            documentTitle: active.title,
            relativePath: active.documentID.relativePath,
            isEditable: isEditable,
            saveState: saveState,
            canSave: isEditable && hasUnsavedChanges && !saveState.isSaving && conflict == nil,
            canReturnToReader: true,
            draftRecovery: draftRecovery,
            conflict: conflict,
            lineEndingDisplayLabel: Self.lineEndingLabel(for: active.encodingProfile),
            statusMessage: statusMessage,
            undoResetRevision: undoResetRevision
        )
    }

    /// Action callbacks wired directly to `EditorPane`.
    public var paneActions: EditorPaneActions {
        EditorPaneActions(
            onSave: { [weak self] in
                self?.requestSave()
            },
            onReturnToReader: { [weak self] offset in
                self?.requestReturnToReader(sourceUTF16Offset: offset)
            },
            onRecoverDraft: { [weak self] in
                self?.requestRecoverDraft()
            },
            onDiscardDraft: { [weak self] in
                self?.requestDiscardDraft()
            },
            onSaveAfterConflictReview: { [weak self] in
                self?.requestSaveAfterConflictReview()
            },
            onUseDiskVersion: { [weak self] in
                self?.requestUseDiskVersion()
            },
            onDismissStatusMessage: { [weak self] in
                self?.dismissStatusMessage()
            }
        )
    }

    // MARK: - Private Internal Models

    private struct ActiveDocumentContext {
        var documentID: DocumentID
        var library: LibraryRecord
        var title: String
        var baseRawData: Data
        var baseRevision: String
        var baseEditorText: String
        var encodingProfile: SourceEncodingProfile
        var baseFilesystemIdentity: FilesystemIdentity?
        var relocatedFrom: DocumentID?
        var draftCreatedAt: Date?
    }

    private enum PendingRecoverableDraft {
        case valid(
            draft: EditorDraft,
            sourceDocumentID: DocumentID,
            relocatedFrom: DocumentID?,
            diskRelation: EditorDraftDiskRelation
        )
        case invalid(
            sourceDocumentID: DocumentID,
            reason: EditorDraftInvalidReason
        )

        var sourceDocumentID: DocumentID {
            switch self {
            case .valid(_, let sourceID, _, _):
                return sourceID
            case .invalid(let sourceID, _):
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
            generation: UInt64,
            requiresPriorDraftCheck: Bool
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
                    return .blocked("drafts storage path is not a safe directory")
                }
                if Darwin.access(draftsDirectoryURL.path, R_OK | X_OK) != 0 {
                    return .blocked(Self.posixMessage(errno))
                }
                return .accessible
            }

            let err = errno
            if err == ENOENT {
                let parentURL = draftsDirectoryURL.deletingLastPathComponent()
                var parentStat = stat()
                if lstat(parentURL.path, &parentStat) == 0 {
                    if (parentStat.st_mode & S_IFMT) != S_IFDIR {
                        return .blocked("drafts storage parent path is not a directory")
                    }
                    if Darwin.access(parentURL.path, R_OK | X_OK) != 0 {
                        return .blocked(Self.posixMessage(errno))
                    }
                } else {
                    let parentErr = errno
                    if parentErr != ENOENT {
                        return .blocked(Self.posixMessage(parentErr))
                    }
                }
                return .missing
            }

            return .blocked(Self.posixMessage(err))
        }

        private static func posixMessage(_ code: Int32) -> String {
            if let cString = Darwin.strerror(code) {
                return String(cString: cString)
            }
            return "POSIX error \(code)"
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
    @ObservationIgnored private let saveDiskIO: MarkdownEditorDiskIO
    @ObservationIgnored private let draftStorageInspector = DraftStorageInspector()
    @ObservationIgnored private let draftDebounceNanoseconds: UInt64
    @ObservationIgnored private let maxEditableBytes: Int
    @ObservationIgnored private let saveAction: MarkdownEditorSaveAction
    @ObservationIgnored private let nowProvider: @Sendable () -> Date

    @ObservationIgnored private var activeDocument: ActiveDocumentContext?
    @ObservationIgnored private var comparedDiskState: DiskDocumentSnapshot?
    @ObservationIgnored private var pendingRecoverableDraft: PendingRecoverableDraft?

    @ObservationIgnored private var isApplyingProgrammaticState = false
    @ObservationIgnored private var isDiskFileMissing = false
    @ObservationIgnored private var sessionGeneration: UInt64 = 0
    @ObservationIgnored private var openTransitionToken: UInt64 = 0
    @ObservationIgnored private var externalRefreshToken: UInt64 = 0
    @ObservationIgnored private var localEditSequence: UInt64 = 0
    @ObservationIgnored private var draftMutationSequence: UInt64 = 0
    @ObservationIgnored private var enqueuedDraftSequence: UInt64 = 0
    @ObservationIgnored private var persistedDraftSequence: UInt64 = 0
    @ObservationIgnored private var lastAssignedDraftVersion: UInt64 = 0
    @ObservationIgnored private var lastPersistedDraftVersion: UInt64?

    @ObservationIgnored private var draftDebounceToken: UInt64 = 0
    @ObservationIgnored private var draftDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var pendingDraftActions: [DraftQueueAction] = []
    @ObservationIgnored private var draftQueueRunID: UInt64 = 0
    @ObservationIgnored private var activeDraftQueueRunID: UInt64?
    @ObservationIgnored private var draftQueueTask: Task<Void, Never>?
    @ObservationIgnored private var isDraftQueueRunning = false
    @ObservationIgnored private var currentDraftQueueRunHadFailure = false
    @ObservationIgnored private var draftQueueFailureCount: UInt64 = 0
    @ObservationIgnored private var activeStatusBannerIsDraftError = false
    @ObservationIgnored private var requiresPriorDraftCheckBeforePersist = false

    @ObservationIgnored private var activeSaveID: UInt64 = 0
    @ObservationIgnored private var activeSaveTask: Task<MarkdownEditorSaveOutcome, Never>?
    @ObservationIgnored private var inFlightSaveSnapshot: InFlightSaveSnapshot?
    @ObservationIgnored private var uneditedSaveDraftVersions: [UInt64: UInt64] = [:]

    @ObservationIgnored private var activeRenameID: UInt64 = 0
    @ObservationIgnored private var activeRenameTask: Task<Bool, Never>?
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

    init(
        stateURL: URL,
        draftStore: EditorDraftStore,
        draftDebounceNanoseconds: UInt64 = MarkdownEditorSession.defaultDraftDebounceNanoseconds,
        maxEditableBytes: Int = MarkdownEditorSession.defaultMaxEditableBytes,
        saveAction: @escaping MarkdownEditorSaveAction = MarkdownEditorDiskIO.defaultSaveAction,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        let standardizedStateURL = stateURL.standardizedFileURL
        self.stateURL = standardizedStateURL
        self.draftStore = draftStore
        self.diskIO = MarkdownEditorDiskIO(stateURL: standardizedStateURL)
        self.saveDiskIO = MarkdownEditorDiskIO(stateURL: standardizedStateURL)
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
                ?? "Could not save recovery draft before switching documents. Your current edits were kept safely."
            lastDraftPersistenceError = message
            statusMessage = message
            activeStatusBannerIsDraftError = true
            return .rejected(.readFailed(message))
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
        let restoreOutcome = await draftStore.restoreOutcome(
            for: document.id,
            currentDiskRevision: snapshot.revision,
            currentFilesystemIdentity: snapshot.filesystemIdentity,
            renamedFrom: renamedFrom
        )
        let invalidRecordSourceID: DocumentID
        if case .invalidRecord(let reason) = restoreOutcome,
           let renamedFrom,
           renamedFrom != document.id,
           !Self.isBlockedDraftStorageOutcome(storageHealth: storageHealth, invalidReason: reason) {
            if case .missing = await draftStore.loadResult(for: document.id) {
                invalidRecordSourceID = renamedFrom
            } else {
                invalidRecordSourceID = document.id
            }
        } else {
            invalidRecordSourceID = document.id
        }
        let nextVersion = await draftStore.nextVersion(for: document.id)

        guard sessionGeneration == myGeneration else {
            return .superseded
        }

        let title = Self.deriveTitle(from: document)
        let context = ActiveDocumentContext(
            documentID: document.id,
            library: library,
            title: title,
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
        draftMutationSequence = 0
        enqueuedDraftSequence = 0
        persistedDraftSequence = 0
        lastAssignedDraftVersion = nextVersion > 0 ? nextVersion - 1 : 0
        lastPersistedDraftVersion = nil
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
        cancelDraftDebounceTask()

        while shouldEnqueueOutgoingDraft || draftQueueTask != nil || !pendingDraftActions.isEmpty {
            let sequenceBeforeDrain = draftMutationSequence
            if shouldEnqueueOutgoingDraft {
                enqueueCurrentDraftSave()
            } else {
                cancelDraftDebounceTask()
            }

            let drainedCleanly = await drainDraftQueue()
            if !drainedCleanly {
                return false
            }
            guard sessionGeneration == initialGeneration else {
                return true
            }
            if shouldEnqueueOutgoingDraft && draftMutationSequence == sequenceBeforeDrain {
                return false
            }
        }

        return !needsDraftPersistence
    }

    /// Guarantees draft durability before navigating to another document or leaving the editor.
    @discardableResult
    public func flushForNavigation() async -> Bool {
        await flushDraft()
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
                    ?? "Could not save recovery draft before closing. Your current edits were kept safely."
                lastDraftPersistenceError = message
                statusMessage = message
                activeStatusBannerIsDraftError = true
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
        cancelDraftDebounceTask()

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
                statusMessage = Self.pendingRecoveryEditBlockedMessage(for: pending)
                activeStatusBannerIsDraftError = false
            }
            return
        }

        let normalized = EditorSourceNormalizer.normalizeToLF(newText)
        guard !SourceTextCodec.utf8BytesEqual(text, normalized) else { return }

        let previous = text
        isApplyingProgrammaticState = true
        text = normalized
        isApplyingProgrammaticState = false

        handleUserTextChange(previousText: previous)
    }

    /// Updates editor selection from UI bindings or programmatic callers.
    public func updateSelection(_ newSelection: EditorSelection) {
        let clamped = Self.clampSelection(newSelection, in: text)
        guard clamped.location != selection.location || clamped.length != selection.length else { return }

        let previous = selection
        isApplyingProgrammaticState = true
        selection = clamped
        isApplyingProgrammaticState = false

        handleUserSelectionChange(previousSelection: previous)
    }

    public func dismissStatusMessage() {
        statusMessage = nil
        activeStatusBannerIsDraftError = false
    }

    // MARK: - Saving (Standard & Post-Conflict Review)

    /// Saves the active Markdown document atomically via `HumanMarkdownSaveService.save`
    /// using the base SHA-256 revision. Refuses to overwrite an active conflict.
    @discardableResult
    public func save() async -> MarkdownEditorSaveOutcome {
        guard !saveState.isSaving, activeSaveTask == nil else {
            return .unavailable
        }

        await waitForInFlightRename()

        guard let active = activeDocument else {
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
        guard !saveState.isSaving, activeSaveTask == nil else {
            return .unavailable
        }

        await waitForInFlightRename()

        guard let active = activeDocument,
              let compared = comparedDiskState,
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
        guard !saveState.isSaving, activeSaveTask == nil else {
            return false
        }

        await waitForInFlightRename()

        guard let active = activeDocument,
              let expectedComparedRevision = comparedDiskState?.revision,
              conflict != nil,
              !saveState.isSaving,
              activeSaveTask == nil else {
            return false
        }

        let myGeneration = sessionGeneration
        let targetDocID = active.documentID
        let targetLibrary = active.library
        let editSequenceAtStart = localEditSequence
        externalRefreshToken += 1
        let myRefreshToken = externalRefreshToken

        cancelDraftDebounceTask()
        _ = await drainDraftQueue()

        guard sessionGeneration == myGeneration,
              externalRefreshToken == myRefreshToken,
              localEditSequence == editSequenceAtStart,
              !saveState.isSaving,
              activeSaveTask == nil,
              conflict != nil,
              comparedDiskState?.revision == expectedComparedRevision,
              let currentActive = activeDocument,
              currentActive.documentID == targetDocID else {
            return false
        }

        let diskRead = await diskIO.readRegularMarkdownFile(
            relativePath: targetDocID.relativePath,
            in: targetLibrary,
            maxBytes: maxEditableBytes
        )
        guard sessionGeneration == myGeneration,
              externalRefreshToken == myRefreshToken,
              localEditSequence == editSequenceAtStart,
              !saveState.isSaving,
              activeSaveTask == nil,
              conflict != nil,
              comparedDiskState?.revision == expectedComparedRevision,
              activeDocument?.documentID == targetDocID else {
            return false
        }

        let diskSnapshot: DiskDocumentSnapshot
        switch diskRead {
        case .success(let snapshot):
            diskSnapshot = snapshot
        case .failure(let rejection):
            saveState = .failed("Could not reload the on-disk version: \(rejection.userFacingMessage) Your draft was kept safely.")
            return false
        }

        // Refuse to discard the writer's draft if a new third edit landed on disk since comparison.
        if diskSnapshot.revision != expectedComparedRevision {
            if shouldEnqueueOutgoingDraft {
                cancelDraftDebounceTask()
                enqueueCurrentDraftSave()
            }
            comparedDiskState = diskSnapshot
            comparedDiskRevision = diskSnapshot.revision
            conflict = EditorConflictState(
                diskText: diskSnapshot.editorText,
                diskRevisionLabel: Self.shortRevision(diskSnapshot.revision),
                diskModifiedAt: diskSnapshot.modifiedAt,
                reason: "This file changed on disk again since you compared versions. Review the latest on-disk version before replacing your draft."
            )
            saveState = .conflict
            statusMessage = "The file changed on disk again before your draft was replaced. Review the latest version before choosing Use Disk Version."
            activeStatusBannerIsDraftError = false
            return false
        }

        // Guard implicit discard with prior-ownership check:
        // Never discard a draft slot this session does not own (such as a hidden prior draft
        // behind temporarily blocked Drafts/ or a rename destination collision), and never
        // pass an unguarded `upToVersion: nil` from implicit conflict resolution.
        let ownsDraftSlot = !requiresPriorDraftCheckBeforePersist && pendingRecoverableDraft == nil
        if ownsDraftSlot {
            let discardFloor = max(lastAssignedDraftVersion, lastPersistedDraftVersion ?? 0)
            if discardFloor > 0 {
                do {
                    _ = try await draftStore.discard(
                        for: targetDocID,
                        upToVersion: discardFloor
                    )
                } catch {
                    guard sessionGeneration == myGeneration,
                          externalRefreshToken == myRefreshToken,
                          activeDocument?.documentID == targetDocID else {
                        return false
                    }
                    let message = Self.userFacingDraftError(error, action: "discard draft")
                    lastDraftPersistenceError = message
                    saveState = .failed("\(message) Your draft was kept safely.")
                    return false
                }
            }
        }

        guard sessionGeneration == myGeneration,
              externalRefreshToken == myRefreshToken,
              var latestActive = activeDocument,
              latestActive.documentID == targetDocID else {
            return false
        }

        if localEditSequence != editSequenceAtStart {
            lastPersistedDraftVersion = nil
            if shouldEnqueueOutgoingDraft {
                cancelDraftDebounceTask()
                enqueueCurrentDraftSave()
            }
            return false
        }

        latestActive.baseRawData = diskSnapshot.rawData
        latestActive.baseRevision = diskSnapshot.revision
        latestActive.baseEditorText = diskSnapshot.editorText
        latestActive.encodingProfile = diskSnapshot.encodingProfile
        latestActive.baseFilesystemIdentity = diskSnapshot.filesystemIdentity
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
        draftMutationSequence += 1
        enqueuedDraftSequence = draftMutationSequence
        persistedDraftSequence = draftMutationSequence
        lastPersistedDraftVersion = nil
        lastDraftPersistenceError = nil
        activeStatusBannerIsDraftError = false
        statusMessage = "Loaded the current version from disk."
        saveState = .clean
        localEditSequence += 1

        let clampedSelection = Self.clampSelection(selection, in: diskSnapshot.editorText)
        applyProgrammaticTextAndSelection(
            text: diskSnapshot.editorText,
            selection: clampedSelection,
            resetUndo: true
        )

        if !ownsDraftSlot {
            await reconcilePriorDraftAfterSettledCleanState(
                for: targetDocID,
                generation: myGeneration
            )
        } else {
            requiresPriorDraftCheckBeforePersist = false
        }

        return true
    }

    // MARK: - Draft Recovery & Discard

    /// Recovers the persisted draft surfaced in `draftRecovery`, relocating a renamed draft if needed
    /// and entering side-by-side conflict review if disk contents diverged from the draft's base.
    @discardableResult
    public func recoverDraft() async -> MarkdownEditorRecoveryOutcome {
        await waitForInFlightRename()

        guard let active = activeDocument,
              let pending = pendingRecoverableDraft,
              !saveState.isSaving,
              activeSaveTask == nil else {
            return .nothingToRecover
        }

        guard case .valid(let draft, let sourceDocumentID, let relocatedFrom, _) = pending else {
            return .failed("The saved draft is unreadable and cannot be recovered. You can discard it safely.")
        }

        let myGeneration = sessionGeneration
        let targetDocID = active.documentID
        let targetLibrary = active.library
        externalRefreshToken += 1
        let myRefreshToken = externalRefreshToken

        let decodedBase = await diskIO.decodeDraftBase(draft.baseRawData)
        guard sessionGeneration == myGeneration,
              externalRefreshToken == myRefreshToken,
              activeDocument?.documentID == targetDocID,
              pendingRecoverableDraft != nil else {
            return .superseded
        }
        guard let decodedBase else {
            let message = "The saved draft contains invalid UTF-8 base data and cannot be recovered."
            statusMessage = message
            activeStatusBannerIsDraftError = false
            return .failed(message)
        }

        var recoveredDraft = draft
        var ownsTargetDraftSlot = true
        var destinationCollisionDetail: String?
        if sourceDocumentID != targetDocID {
            do {
                let relocateOutcome = try await draftStore.relocateDraft(
                    from: sourceDocumentID,
                    to: targetDocID,
                    updatedAt: nowProvider()
                )
                guard sessionGeneration == myGeneration,
                      externalRefreshToken == myRefreshToken,
                      activeDocument?.documentID == targetDocID,
                      pendingRecoverableDraft != nil else {
                    return .superseded
                }
                switch relocateOutcome {
                case .relocated(let migrated):
                    recoveredDraft = migrated
                case .destinationAlreadyHasDraft:
                    // Keep the user's chosen draft from sourceDocumentID in the editor while
                    // protecting the pre-existing destination draft at targetDocID from overwrite.
                    ownsTargetDraftSlot = false
                    destinationCollisionDetail = "Recovered draft from “\(sourceDocumentID.relativePath)”, while an existing saved draft for “\(targetDocID.relativePath)” was also kept safely. Save to disk to commit these edits and review the earlier draft."
                case .sourceNotFound:
                    return .failed("The saved draft is no longer present on disk.")
                case .invalidSourceRecord(let reason):
                    return .failed(Self.invalidDraftSummary(reason))
                }
            } catch let draftError as EditorDraftStoreError {
                guard sessionGeneration == myGeneration,
                      externalRefreshToken == myRefreshToken,
                      activeDocument?.documentID == targetDocID else {
                    return .superseded
                }
                if case .invalidDraft(let reason) = draftError {
                    let storageHealth = await draftStorageInspector.inspect(
                        draftsDirectoryURL: draftStore.draftsDirectoryURL
                    )
                    guard sessionGeneration == myGeneration,
                          externalRefreshToken == myRefreshToken,
                          activeDocument?.documentID == targetDocID,
                          pendingRecoverableDraft != nil else {
                        return .superseded
                    }
                    if case .blocked = storageHealth {
                        let message = Self.userFacingDraftError(draftError, action: "relocate draft")
                        lastDraftPersistenceError = message
                        statusMessage = message
                        activeStatusBannerIsDraftError = true
                        return .failed(message)
                    }
                    ownsTargetDraftSlot = false
                    destinationCollisionDetail = "Recovered draft from “\(sourceDocumentID.relativePath)”, while an unreadable saved draft for “\(targetDocID.relativePath)” was left untouched (\(Self.invalidDraftSummary(reason))). Save to disk to commit these edits before resolving that draft."
                } else {
                    let message = Self.userFacingDraftError(draftError, action: "relocate draft")
                    lastDraftPersistenceError = message
                    statusMessage = message
                    activeStatusBannerIsDraftError = true
                    return .failed(message)
                }
            } catch {
                guard sessionGeneration == myGeneration,
                      externalRefreshToken == myRefreshToken,
                      activeDocument?.documentID == targetDocID else {
                    return .superseded
                }
                let message = Self.userFacingDraftError(error, action: "relocate draft")
                lastDraftPersistenceError = message
                statusMessage = message
                activeStatusBannerIsDraftError = true
                return .failed(message)
            }
        }

        // Re-read current disk bytes so conflict comparison reflects the latest file on disk.
        let latestDiskResult = await diskIO.readRegularMarkdownFile(
            relativePath: targetDocID.relativePath,
            in: targetLibrary,
            maxBytes: maxEditableBytes
        )
        guard sessionGeneration == myGeneration,
              externalRefreshToken == myRefreshToken,
              !saveState.isSaving,
              activeSaveTask == nil,
              pendingRecoverableDraft != nil,
              var latestActive = activeDocument,
              latestActive.documentID == targetDocID else {
            return .superseded
        }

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
            lastAssignedDraftVersion = max(lastAssignedDraftVersion, recoveredDraft.version)
            lastPersistedDraftVersion = recoveredDraft.version
            draftMutationSequence += 1
            enqueuedDraftSequence = draftMutationSequence
            persistedDraftSequence = draftMutationSequence
            lastDraftPersistenceError = nil
            activeStatusBannerIsDraftError = false
            requiresPriorDraftCheckBeforePersist = false
        } else {
            lastPersistedDraftVersion = nil
            draftMutationSequence += 1
            enqueuedDraftSequence = persistedDraftSequence
            lastDraftPersistenceError = destinationCollisionDetail
            activeStatusBannerIsDraftError = (destinationCollisionDetail != nil)
            requiresPriorDraftCheckBeforePersist = true
        }

        let normalizedDraftText = EditorSourceNormalizer.normalizeToLF(recoveredDraft.editedText)
        let restoredSelection = Self.clampSelection(
            Self.fromCoreSelection(recoveredDraft.selection),
            in: normalizedDraftText
        )
        applyProgrammaticTextAndSelection(
            text: normalizedDraftText,
            selection: restoredSelection,
            resetUndo: true
        )
        localEditSequence += 1
        hasUnsavedChanges = !SourceTextCodec.utf8BytesEqual(text, latestActive.baseEditorText)

        if let disk = currentDiskSnapshot {
            if disk.revision != recoveredDraft.baseRevision {
                comparedDiskState = disk
                comparedDiskRevision = disk.revision
                conflict = EditorConflictState(
                    diskText: disk.editorText,
                    diskRevisionLabel: Self.shortRevision(disk.revision),
                    diskModifiedAt: disk.modifiedAt,
                    reason: "This file changed on disk since your draft was saved. Compare your draft with the on-disk version before saving."
                )
                saveState = .conflict
                statusMessage = ownsTargetDraftSlot ? nil : destinationCollisionDetail
                return .recovered(hasConflict: true)
            } else {
                comparedDiskState = nil
                comparedDiskRevision = nil
                conflict = nil
                saveState = hasUnsavedChanges ? .dirty : .clean
                statusMessage = ownsTargetDraftSlot
                    ? "Recovered your saved draft. Save when ready to update the file on disk."
                    : destinationCollisionDetail
                return .recovered(hasConflict: false)
            }
        } else if let failure = diskReadFailure {
            comparedDiskState = nil
            comparedDiskRevision = nil
            conflict = nil
            saveState = .failed("Recovered your draft, but the file on disk could not be read: \(failure.userFacingMessage)")
            statusMessage = ownsTargetDraftSlot ? nil : destinationCollisionDetail
            return .recovered(hasConflict: false)
        }

        return .recovered(hasConflict: false)
    }

    /// Deliberately discards the persisted recoverable draft without touching the file on disk
    /// or drafts belonging to any other document.
    @discardableResult
    public func discardDraft() async -> MarkdownEditorDiscardOutcome {
        await waitForInFlightRename()

        guard let active = activeDocument,
              let pending = pendingRecoverableDraft else {
            return .nothingToDiscard
        }

        let myGeneration = sessionGeneration
        let targetDocID = active.documentID
        let discardTargetID = pending.sourceDocumentID
        externalRefreshToken += 1
        let myRefreshToken = externalRefreshToken
        let upToVersion: UInt64?
        switch pending {
        case .valid(let draft, _, _, _):
            upToVersion = draft.version
        case .invalid:
            upToVersion = nil
        }

        _ = await drainDraftQueue()
        guard sessionGeneration == myGeneration,
              externalRefreshToken == myRefreshToken,
              activeDocument?.documentID == targetDocID,
              pendingRecoverableDraft != nil else {
            return .superseded
        }

        let discardResult: EditorDraftDiscardOutcome
        do {
            discardResult = try await draftStore.discard(for: discardTargetID, upToVersion: upToVersion)
        } catch {
            guard sessionGeneration == myGeneration,
                  externalRefreshToken == myRefreshToken,
                  activeDocument?.documentID == targetDocID else {
                return .superseded
            }
            let message = Self.userFacingDraftError(error, action: "discard draft")
            lastDraftPersistenceError = message
            statusMessage = message
            activeStatusBannerIsDraftError = true
            return .failed(message)
        }

        guard sessionGeneration == myGeneration,
              externalRefreshToken == myRefreshToken,
              activeDocument?.documentID == targetDocID,
              pendingRecoverableDraft != nil else {
            return .superseded
        }

        pendingRecoverableDraft = nil
        draftRecovery = nil
        isEditable = !isDiskFileMissing
        lastDraftPersistenceError = nil
        activeStatusBannerIsDraftError = false
        statusMessage = "Saved draft discarded."

        if let upToVersion, discardTargetID == targetDocID {
            lastAssignedDraftVersion = max(lastAssignedDraftVersion, upToVersion)
        }

        let targetSlotWasIgnoredStale: Bool
        if case .ignoredStale = discardResult {
            targetSlotWasIgnoredStale = true
        } else {
            targetSlotWasIgnoredStale = false
        }

        if discardTargetID != targetDocID || targetSlotWasIgnoredStale {
            // Discarding a source draft from another path (or encountering a newer version) does
            // not clear targetDocID's own draft slot; inspect targetDocID immediately so any
            // waiting draft or invalid record becomes visible right away.
            requiresPriorDraftCheckBeforePersist = true
            await reconcilePriorDraftAfterSettledCleanState(
                for: targetDocID,
                generation: myGeneration
            )
        } else {
            requiresPriorDraftCheckBeforePersist = false
        }

        // If any unsaved edits exist once recovery is cleared and slot is owned, schedule persistence now.
        if hasUnsavedChanges && pendingRecoverableDraft == nil && !requiresPriorDraftCheckBeforePersist {
            draftMutationSequence += 1
            scheduleDebouncedDraftSave()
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

        if let currentRevision {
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
                    cancelDraftDebounceTask()
                    enqueueCurrentDraftSave()
                }
                saveState = .failed("This file was removed on disk. Your unsaved draft was kept safely.")
            } else {
                isEditable = false
                saveState = .failed("This file was removed on disk.")
            }
            return .fileMissing

        case .failure(let rejection):
            if shouldEnqueueOutgoingDraft {
                cancelDraftDebounceTask()
                enqueueCurrentDraftSave()
            }
            let message = rejection.userFacingMessage
            saveState = .failed("Could not reload changes from disk: \(message)")
            return .failed(message)

        case .success(let disk):
            isDiskFileMissing = false
            if disk.revision == latestActive.baseRevision {
                isEditable = (pendingRecoverableDraft == nil)
                if conflict != nil {
                    comparedDiskState = nil
                    comparedDiskRevision = nil
                    conflict = nil
                    saveState = hasUnsavedChanges ? .dirty : .clean
                    statusMessage = "The file on disk matches your editing base again."
                    activeStatusBannerIsDraftError = false
                } else if case .failed = saveState {
                    saveState = hasUnsavedChanges ? .dirty : .clean
                }
                return .unchanged
            }

            if hasUnsavedChanges || conflict != nil {
                // Preserve both versions and ensure the human draft is durable on disk.
                if shouldEnqueueOutgoingDraft {
                    cancelDraftDebounceTask()
                    enqueueCurrentDraftSave()
                }
                let reason: String
                if conflict != nil {
                    reason = "This file changed on disk again while you were reviewing. Compare your draft with the latest on-disk version before saving."
                } else {
                    reason = "This file changed on disk while you were editing. Compare your draft with the disk version before saving."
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
            latestActive.baseRawData = disk.rawData
            latestActive.baseRevision = disk.revision
            latestActive.baseEditorText = disk.editorText
            latestActive.encodingProfile = disk.encodingProfile
            latestActive.baseFilesystemIdentity = disk.filesystemIdentity
            activeDocument = latestActive

            baseRevision = disk.revision
            encodingProfile = disk.encodingProfile
            isEditable = (pendingRecoverableDraft == nil)
            saveState = .clean
            statusMessage = "Reloaded changes from disk."
            activeStatusBannerIsDraftError = false

            let safeSelection = Self.clampSelection(selection, in: disk.editorText)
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
    public func handleExternalRenames(_ renames: [DocumentID: DocumentID]) async -> Bool {
        guard !renames.isEmpty else { return true }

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

            return await self.performExternalRenames(renames)
        }

        activeRenameTask = renameTask
        let result = await renameTask.value
        if activeRenameID == myRenameID {
            activeRenameTask = nil
        }
        return result
    }

    private func performExternalRenames(_ renames: [DocumentID: DocumentID]) async -> Bool {
        let activeOldID = activeDocument?.documentID
        let myGeneration = sessionGeneration

        let flushOK: Bool
        if let activeOldID,
           renames[activeOldID] != nil || renames.values.contains(activeOldID) {
            flushOK = await flushDraft()
        } else {
            flushOK = await drainDraftQueue()
        }

        guard sessionGeneration == myGeneration else {
            return flushOK
        }

        let hadUnverifiedPriorDraftBeforeRename = requiresPriorDraftCheckBeforePersist
        let hadPendingRecoveryBeforeRename = (pendingRecoverableDraft != nil)

        // Hold back new debounced or queued draft actions while applyRenames and destination
        // inspection are in flight so keystrokes typed during awaits never queue stale work
        // against the pre-rename DocumentID.
        cancelDraftDebounceTask()
        isApplyingExternalRename = true
        defer {
            isApplyingExternalRename = false
        }

        let outcomes: [DocumentID: EditorDraftRelocateOutcome]
        var applyRenamesError: Error?
        do {
            outcomes = try await draftStore.applyRenames(renames, updatedAt: nowProvider())
        } catch {
            outcomes = [:]
            applyRenamesError = error
        }

        guard sessionGeneration == myGeneration,
              let currentActive = activeDocument,
              let oldID = activeOldID,
              currentActive.documentID == oldID else {
            if let applyRenamesError, sessionGeneration == myGeneration {
                let message = Self.userFacingDraftError(applyRenamesError, action: "relocate renamed draft")
                lastDraftPersistenceError = message
                statusMessage = message
                activeStatusBannerIsDraftError = true
                return false
            }
            return flushOK && applyRenamesError == nil
        }

        guard let newID = renames[oldID] else {
            if let applyRenamesError {
                let message = Self.userFacingDraftError(applyRenamesError, action: "relocate renamed draft")
                lastDraftPersistenceError = message
                statusMessage = message
                activeStatusBannerIsDraftError = true
                isApplyingExternalRename = false
                resumeDeferredDraftWorkAfterRename()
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
                lastPersistedDraftVersion = nil
                requiresPriorDraftCheckBeforePersist = true
                if !hasUnsavedChanges && conflict == nil && pendingRecoverableDraft == nil {
                    await reconcilePriorDraftAfterSettledCleanState(for: oldID, generation: myGeneration)
                }
            }

            isApplyingExternalRename = false
            resumeDeferredDraftWorkAfterRename()
            return flushOK
        }

        if newID == oldID {
            if let applyRenamesError {
                let message = Self.userFacingDraftError(applyRenamesError, action: "relocate renamed draft")
                lastDraftPersistenceError = message
                statusMessage = message
                activeStatusBannerIsDraftError = true
                isApplyingExternalRename = false
                resumeDeferredDraftWorkAfterRename()
                return false
            }
            isApplyingExternalRename = false
            resumeDeferredDraftWorkAfterRename()
            return flushOK
        }

        // Validate destination path before rebinding so invalid paths never corrupt activeDocument.
        if case .failure = MarkdownEditorDiskIO.validateRelativeMarkdownPath(newID.relativePath) {
            if let applyRenamesError {
                let message = Self.userFacingDraftError(applyRenamesError, action: "relocate renamed draft")
                lastDraftPersistenceError = message
                statusMessage = message
                activeStatusBannerIsDraftError = true
            }
            isApplyingExternalRename = false
            resumeDeferredDraftWorkAfterRename()
            return false
        }

        pruneQueuedDraftActions(for: oldID)
        pruneQueuedDraftActions(for: newID)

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

        let destinationLoadResult: EditorDraftLoadResult?
        let destinationNextVersion: UInt64
        if relocatedDraftFromOldID != nil {
            destinationLoadResult = nil
            destinationNextVersion = 0
        } else {
            let loadedDestination = await draftStore.loadResult(for: newID)
            destinationLoadResult = loadedDestination
            if case .missing = loadedDestination {
                destinationNextVersion = await draftStore.nextVersion(for: newID)
            } else {
                destinationNextVersion = 0
            }
        }

        guard sessionGeneration == myGeneration,
              var latestActive = activeDocument,
              latestActive.documentID == oldID else {
            return false
        }

        latestActive.documentID = newID
        latestActive.relocatedFrom = latestActive.relocatedFrom ?? oldID
        if latestActive.title == Self.fallbackTitle(for: oldID) {
            latestActive.title = Self.fallbackTitle(for: newID)
        }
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
            if hadPendingRecoveryBeforeRename, let pending = pendingRecoverableDraft {
                switch pending {
                case .valid(_, let sourceID, _, let relation):
                    if sourceID == oldID {
                        pendingRecoverableDraft = .valid(
                            draft: migrated,
                            sourceDocumentID: newID,
                            relocatedFrom: oldID,
                            diskRelation: relation
                        )
                        draftRecovery = Self.makeRecoveryState(
                            for: migrated,
                            relocatedFrom: oldID,
                            diskRelation: relation
                        )
                    }
                case .invalid(_, let reason):
                    pendingRecoverableDraft = .invalid(sourceDocumentID: pending.sourceDocumentID, reason: reason)
                }
                lastAssignedDraftVersion = max(lastAssignedDraftVersion, migrated.version)
                lastPersistedDraftVersion = nil
                isEditable = false
                requiresPriorDraftCheckBeforePersist = hadUnverifiedPriorDraftBeforeRename
                isApplyingExternalRename = false
                resumeDeferredDraftWorkAfterRename()
                return flushOK
            }

            if !hadUnverifiedPriorDraftBeforeRename && flushOK {
                // Verified relocation of this session's own draft (including swaps and chains).
                lastAssignedDraftVersion = max(lastAssignedDraftVersion, migrated.version)
                lastPersistedDraftVersion = migrated.version
                requiresPriorDraftCheckBeforePersist = false
                isEditable = (pendingRecoverableDraft == nil)
                isApplyingExternalRename = false

                if !hasUnsavedChanges && conflict == nil && pendingRecoverableDraft == nil {
                    // User undid back to clean while rename was in flight: clean up our migrated draft.
                    enqueueDraftAction(
                        .discard(
                            documentID: newID,
                            upToVersion: migrated.version,
                            generation: myGeneration,
                            requiresPriorDraftCheck: false
                        )
                    )
                } else if hasUnsavedChanges {
                    statusMessage = "File moved to \(newID.relativePath). Your unsaved edits were kept."
                    activeStatusBannerIsDraftError = false
                    resumeDeferredDraftWorkAfterRename()
                }
                return true
            }

            // applyRenames relocated a hidden/unverified prior draft rather than our unpersisted
            // live edits. Keep the prior draft protected instead of adopting ownership.
            lastPersistedDraftVersion = nil
            lastAssignedDraftVersion = max(lastAssignedDraftVersion, migrated.version)
            requiresPriorDraftCheckBeforePersist = true
            isApplyingExternalRename = false
            if !hasUnsavedChanges && conflict == nil && pendingRecoverableDraft == nil {
                applyDestinationRestoreState(
                    for: newID,
                    baseRevision: latestActive.baseRevision,
                    storageHealth: storageHealth,
                    loadResult: .loaded(migrated),
                    isAfterRename: true
                )
                return true
            }
            isEditable = (pendingRecoverableDraft == nil)
            let message = "File moved to \(newID.relativePath), where an earlier saved draft also exists. Both your live edits and the earlier draft were kept safely — save to disk or reopen to review the earlier draft."
            lastDraftPersistenceError = message
            statusMessage = message
            activeStatusBannerIsDraftError = true
            return false
        }

        // Source draft was NOT cleanly relocated into newID (.destinationAlreadyHasDraft,
        // .sourceNotFound, .invalidSourceRecord, blocked storage, or applyRenames failure).
        // Never assume ownership of newID's draft slot without verifying it is empty.
        lastPersistedDraftVersion = nil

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

            isApplyingExternalRename = false
            if destinationOccupiedOrBlocked {
                requiresPriorDraftCheckBeforePersist = true
                let detail: String
                if case .blocked(let reason) = storageHealth {
                    detail = "File moved to \(newID.relativePath), but recovery drafts storage is unavailable (\(reason))."
                } else if case .some(.loaded) = destinationLoadResult {
                    detail = "File moved to \(newID.relativePath), which also has a saved recovery draft. Both drafts were kept safely — recover or discard the current draft first to review the other."
                } else {
                    detail = "File moved to \(newID.relativePath), which also has an unreadable saved draft record. Both draft slots were kept safely."
                }
                lastDraftPersistenceError = detail
                statusMessage = detail
                activeStatusBannerIsDraftError = true
                return false
            }

            requiresPriorDraftCheckBeforePersist = hadUnverifiedPriorDraftBeforeRename
            lastAssignedDraftVersion = max(
                lastAssignedDraftVersion,
                destinationNextVersion > 0 ? destinationNextVersion - 1 : 0
            )
            return flushOK && applyRenamesError == nil
        }

        if storageIsBlocked {
            requiresPriorDraftCheckBeforePersist = true
            isEditable = true
            isApplyingExternalRename = false
            let detail: String
            if case .blocked(let reason) = storageHealth {
                detail = "File moved to \(newID.relativePath), but recovery drafts storage is unavailable (\(reason)). Your edits stay in memory until draft storage is available."
            } else {
                detail = "File moved to \(newID.relativePath), but recovery drafts storage is unavailable."
            }
            lastDraftPersistenceError = detail
            statusMessage = detail
            activeStatusBannerIsDraftError = true
            return false
        }

        isApplyingExternalRename = false
        switch destinationLoadResult ?? .missing {
        case .missing:
            if let applyRenamesError {
                requiresPriorDraftCheckBeforePersist = true
                isEditable = true
                let message = Self.userFacingDraftError(applyRenamesError, action: "relocate renamed draft")
                lastDraftPersistenceError = message
                statusMessage = message
                activeStatusBannerIsDraftError = true
                return false
            }

            requiresPriorDraftCheckBeforePersist = false
            lastAssignedDraftVersion = max(
                lastAssignedDraftVersion,
                destinationNextVersion > 0 ? destinationNextVersion - 1 : 0
            )
            isEditable = true

            if hasUnsavedChanges {
                resumeDeferredDraftWorkAfterRename()
                if flushOK {
                    statusMessage = "File moved to \(newID.relativePath). Your unsaved edits were kept."
                    activeStatusBannerIsDraftError = false
                }
            }
            return flushOK

        case .loaded(let existingDestDraft):
            requiresPriorDraftCheckBeforePersist = true
            lastAssignedDraftVersion = max(lastAssignedDraftVersion, existingDestDraft.version)

            if !hasUnsavedChanges && conflict == nil {
                applyDestinationRestoreState(
                    for: newID,
                    baseRevision: latestActive.baseRevision,
                    storageHealth: storageHealth,
                    loadResult: .loaded(existingDestDraft),
                    isAfterRename: true
                )
                return true
            }

            isEditable = true
            let message = "File moved to \(newID.relativePath), which already has a saved recovery draft. Both drafts and your live edits were kept safely — save to disk to commit your edits and review the earlier draft."
            lastDraftPersistenceError = message
            statusMessage = message
            activeStatusBannerIsDraftError = true
            return false

        case .invalid(let reason):
            requiresPriorDraftCheckBeforePersist = true

            if !hasUnsavedChanges && conflict == nil {
                applyDestinationRestoreState(
                    for: newID,
                    baseRevision: latestActive.baseRevision,
                    storageHealth: storageHealth,
                    loadResult: .invalid(reason),
                    isAfterRename: true
                )
                return false
            }

            isEditable = true
            let message = "File moved to \(newID.relativePath), which has an unreadable saved draft (\(Self.invalidDraftSummary(reason))). Your live edits were kept safely in memory — save to disk before resolving that draft."
            lastDraftPersistenceError = message
            statusMessage = message
            activeStatusBannerIsDraftError = true
            return false
        }
    }

    // MARK: - Synchronous Action Triggers (for EditorPaneActions)

    public func requestSave() {
        let scheduledGeneration = sessionGeneration
        Task { @MainActor [weak self] in
            guard let self, self.sessionGeneration == scheduledGeneration else { return }
            _ = await self.save()
        }
    }

    public func requestSaveAfterConflictReview() {
        let scheduledGeneration = sessionGeneration
        Task { @MainActor [weak self] in
            guard let self, self.sessionGeneration == scheduledGeneration else { return }
            _ = await self.saveAfterConflictReview()
        }
    }

    public func requestUseDiskVersion() {
        let scheduledGeneration = sessionGeneration
        Task { @MainActor [weak self] in
            guard let self, self.sessionGeneration == scheduledGeneration else { return }
            _ = await self.useDiskVersion()
        }
    }

    public func requestRecoverDraft() {
        let scheduledGeneration = sessionGeneration
        Task { @MainActor [weak self] in
            guard let self, self.sessionGeneration == scheduledGeneration else { return }
            _ = await self.recoverDraft()
        }
    }

    public func requestDiscardDraft() {
        let scheduledGeneration = sessionGeneration
        Task { @MainActor [weak self] in
            guard let self, self.sessionGeneration == scheduledGeneration else { return }
            _ = await self.discardDraft()
        }
    }

    public func requestReturnToReader(sourceUTF16Offset: Int) {
        let scheduledGeneration = sessionGeneration
        Task { @MainActor [weak self] in
            guard let self, self.sessionGeneration == scheduledGeneration else { return }
            _ = await self.returnToReader(sourceUTF16Offset: sourceUTF16Offset)
        }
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
        let myGeneration = sessionGeneration
        activeSaveID &+= 1
        let mySaveID = activeSaveID
        externalRefreshToken += 1

        let targetDocID = active.documentID
        let targetLibrary = active.library
        let capturedStateURL = stateURL
        let capturedMaxBytes = maxEditableBytes
        let capturedSaveAction = saveAction
        let capturedSaveDiskIO = saveDiskIO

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

            // Flush any dirty draft before launching disk save so failure/crash never drops edits.
            if self.pendingRecoverableDraft == nil
                && (self.needsDraftPersistence || self.draftQueueTask != nil || !self.pendingDraftActions.isEmpty) {
                _ = await self.flushDraft()
                guard self.sessionGeneration == myGeneration,
                      let refreshedActive = self.activeDocument,
                      refreshedActive.documentID == targetDocID else {
                    self.uneditedSaveDraftVersions.removeValue(forKey: mySaveID)
                    if self.sessionGeneration == myGeneration,
                       self.activeDocument != nil,
                       self.saveState.isSaving {
                        self.saveState = self.conflict != nil ? .conflict : (self.hasUnsavedChanges ? .dirty : .clean)
                    }
                    return .superseded
                }
            }

            let snapshotEditedText = self.text
            let draftVersionAtSaveStart = (self.pendingRecoverableDraft == nil && !self.requiresPriorDraftCheckBeforePersist)
                ? self.lastPersistedDraftVersion
                : nil
            self.inFlightSaveSnapshot = InFlightSaveSnapshot(
                saveID: mySaveID,
                generation: myGeneration,
                documentID: targetDocID,
                savedEditorText: snapshotEditedText,
                preSaveDraftVersion: draftVersionAtSaveStart
            )

            let diskSaveResult = await capturedSaveDiskIO.encodeAndSave(
                library: targetLibrary,
                relativePath: targetDocID.relativePath,
                expectedRevision: expectedRevision,
                editedText: snapshotEditedText,
                referenceEditorText: referenceEditorText,
                referenceRawData: referenceRawData,
                referenceProfile: referenceProfile,
                stateURL: capturedStateURL,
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
                    enqueueDraftAction(
                        .discard(
                            documentID: targetDocumentID,
                            upToVersion: discardFloor,
                            generation: saveGeneration,
                            requiresPriorDraftCheck: false
                        )
                    )
                }
                onSaveCompleted?(
                    MarkdownEditorSaveCompletion(
                        documentID: targetDocumentID,
                        writeResult: writeResult,
                        savedData: savedData,
                        savedText: savedEditorText,
                        encodingProfile: savedProfile,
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

            baseRevision = writeResult.revision
            encodingProfile = savedProfile
            comparedDiskState = nil
            comparedDiskRevision = nil
            conflict = nil

            let editedDuringSave = !SourceTextCodec.utf8BytesEqual(text, savedEditorText)

            cancelDraftDebounceTask()

            if editedDuringSave {
                // Preserve real user edits typed while the asynchronous save was in flight.
                hasUnsavedChanges = true
                saveState = .dirty
                draftMutationSequence += 1
                if pendingRecoverableDraft == nil {
                    enqueueCurrentDraftSave()
                }
            } else {
                hasUnsavedChanges = false
                draftMutationSequence += 1
                enqueuedDraftSequence = draftMutationSequence
                persistedDraftSequence = draftMutationSequence
                currentActive.draftCreatedAt = nil
                activeDocument = currentActive
                saveState = .saved(nowProvider())
                if pendingRecoverableDraft == nil && !requiresPriorDraftCheckBeforePersist {
                    let discardFloor = max(
                        max(draftVersionAtSaveStart ?? 0, extraUneditedDraftVersion ?? 0),
                        max(lastPersistedDraftVersion ?? 0, lastAssignedDraftVersion)
                    )
                    if discardFloor > 0 {
                        enqueueDraftAction(
                            .discard(
                                documentID: targetDocumentID,
                                upToVersion: discardFloor,
                                generation: saveGeneration,
                                requiresPriorDraftCheck: false
                            )
                        )
                    }
                }
            }

            onSaveCompleted?(
                MarkdownEditorSaveCompletion(
                    documentID: targetDocumentID,
                    writeResult: writeResult,
                    savedData: savedData,
                    savedText: savedEditorText,
                    encodingProfile: savedProfile,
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
                cancelDraftDebounceTask()
                enqueueCurrentDraftSave()
            }

            switch latestDiskRead {
            case .success(let disk):
                let reason = isConflictReviewSave
                    ? "This file changed on disk again while saving. Review the latest on-disk version before saving."
                    : "This file changed on disk while you were editing. Compare your draft with the disk version before saving."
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
                    statusMessage = "Detected another change on disk before commit. Review the updated diff before saving."
                    activeStatusBannerIsDraftError = false
                }
                return .conflict(currentDiskRevision: disk.revision)

            case .failure(let rejection):
                let message = "The file changed on disk and could not be reloaded (\(rejection.userFacingMessage)). Your draft was kept safely."
                saveState = .failed(message)
                return .conflict(currentDiskRevision: writeConflict.currentRevision)
            }

        case .failed(let message):
            guard isStillActiveDocument else {
                restoreSavingStateIfSameGeneration()
                return .superseded
            }

            if shouldEnqueueOutgoingDraft {
                cancelDraftDebounceTask()
                enqueueCurrentDraftSave()
            }
            saveState = .failed(message)
            return .failed(message)
        }
    }

    // MARK: - Private Edit & Debounced Draft Queue Handling

    private func handleUserTextChange(previousText: String) {
        guard let active = activeDocument,
              isEditable,
              pendingRecoverableDraft == nil else {
            isApplyingProgrammaticState = true
            text = previousText
            isApplyingProgrammaticState = false
            if let pending = pendingRecoverableDraft {
                statusMessage = Self.pendingRecoveryEditBlockedMessage(for: pending)
                activeStatusBannerIsDraftError = false
            }
            return
        }

        if EditorSourceNormalizer.containsNonLFLineEndings(text) {
            let normalized = EditorSourceNormalizer.normalizeToLF(text)
            isApplyingProgrammaticState = true
            text = normalized
            isApplyingProgrammaticState = false
        }

        guard !SourceTextCodec.utf8BytesEqual(previousText, text) else {
            return
        }

        let clampedSelection = Self.clampSelection(selection, in: text)
        if clampedSelection.location != selection.location || clampedSelection.length != selection.length {
            isApplyingProgrammaticState = true
            selection = clampedSelection
            isApplyingProgrammaticState = false
        }

        localEditSequence += 1
        let dirty = !SourceTextCodec.utf8BytesEqual(text, active.baseEditorText)
        hasUnsavedChanges = dirty

        if !saveState.isSaving {
            if conflict != nil {
                saveState = .conflict
            } else {
                saveState = dirty ? .dirty : .clean
            }
        }

        if dirty {
            draftMutationSequence += 1
            if !isApplyingExternalRename {
                scheduleDebouncedDraftSave()
            }
        } else {
            cancelDraftDebounceTask()
            draftMutationSequence += 1
            enqueuedDraftSequence = draftMutationSequence
            persistedDraftSequence = draftMutationSequence
            if conflict == nil {
                var updatedActive = active
                updatedActive.draftCreatedAt = nil
                activeDocument = updatedActive

                let prunedQueuedSave = pruneQueuedSaves(for: active.documentID)
                if !isApplyingExternalRename && !requiresPriorDraftCheckBeforePersist {
                    let discardVersion = max(lastAssignedDraftVersion, lastPersistedDraftVersion ?? 0)
                    if discardVersion > 0,
                       lastPersistedDraftVersion != nil
                       || isDraftQueueRunning
                       || prunedQueuedSave {
                        enqueueDraftAction(
                            .discard(
                                documentID: active.documentID,
                                upToVersion: discardVersion,
                                generation: sessionGeneration,
                                requiresPriorDraftCheck: false
                            )
                        )
                    }
                }
            }
        }
    }

    private func handleUserSelectionChange(previousSelection: EditorSelection) {
        let clamped = Self.clampSelection(selection, in: text)
        if clamped.location != selection.location || clamped.length != selection.length {
            isApplyingProgrammaticState = true
            selection = clamped
            isApplyingProgrammaticState = false
        }

        guard clamped.location != previousSelection.location || clamped.length != previousSelection.length else {
            return
        }

        guard activeDocument != nil,
              pendingRecoverableDraft == nil,
              hasUnsavedChanges else {
            return
        }

        if let snapshot = inFlightSaveSnapshot,
           snapshot.generation == sessionGeneration,
           snapshot.documentID == activeDocument?.documentID,
           SourceTextCodec.utf8BytesEqual(text, snapshot.savedEditorText) {
            return
        }

        draftMutationSequence += 1
        if !isApplyingExternalRename {
            scheduleDebouncedDraftSave()
        }
    }

    private func cancelDraftDebounceTask() {
        draftDebounceToken &+= 1
        draftDebounceTask?.cancel()
        draftDebounceTask = nil
    }

    private func scheduleDebouncedDraftSave() {
        cancelDraftDebounceTask()
        guard !isApplyingExternalRename else { return }
        let scheduledGeneration = sessionGeneration
        let myDebounceToken = draftDebounceToken
        let delay = draftDebounceNanoseconds

        draftDebounceTask = Task { @MainActor [weak self] in
            if delay > 0 {
                do {
                    try await Task.sleep(nanoseconds: delay)
                } catch {
                    return
                }
            }
            guard let self,
                  !Task.isCancelled,
                  !self.isApplyingExternalRename,
                  self.draftDebounceToken == myDebounceToken,
                  self.sessionGeneration == scheduledGeneration,
                  self.pendingRecoverableDraft == nil,
                  self.shouldEnqueueOutgoingDraft else {
                return
            }
            self.draftDebounceTask = nil
            self.enqueueCurrentDraftSave()
        }
    }

    /// True when an in-flight disk save for the current document has already persisted a pre-save
    /// draft and entered disk IO with the exact current editor text.
    private var isActiveBufferCoveredByInFlightSave: Bool {
        guard let active = activeDocument,
              let snapshot = inFlightSaveSnapshot,
              snapshot.generation == sessionGeneration,
              snapshot.documentID == active.documentID,
              let preSaveVersion = snapshot.preSaveDraftVersion,
              lastAssignedDraftVersion == preSaveVersion,
              lastPersistedDraftVersion == preSaveVersion,
              !hasQueuedSave(for: active.documentID) else {
            return false
        }
        return SourceTextCodec.utf8BytesEqual(text, snapshot.savedEditorText)
    }

    /// True when the active document has unsaved edits whose current draft state is not yet
    /// durably persisted in `EditorDraftStore` (and not already covered by an in-flight disk save).
    private var needsDraftPersistence: Bool {
        guard activeDocument != nil,
              pendingRecoverableDraft == nil,
              hasUnsavedChanges else {
            return false
        }
        if isActiveBufferCoveredByInFlightSave {
            return false
        }
        return persistedDraftSequence < draftMutationSequence || lastPersistedDraftVersion == nil
    }

    /// True when a new `.save` action needs to be enqueued for the current draft state.
    private var shouldEnqueueOutgoingDraft: Bool {
        guard needsDraftPersistence else {
            return false
        }
        guard let activeDocID = activeDocument?.documentID else {
            return false
        }
        return enqueuedDraftSequence < draftMutationSequence
            || (!isDraftQueueRunning && !hasQueuedSave(for: activeDocID))
    }

    private func flushOutgoingDraftIfNeeded(
        expectedTransitionToken: UInt64,
        expectedGeneration: UInt64
    ) async -> OutgoingDraftFlushResult {
        cancelDraftDebounceTask()

        while shouldEnqueueOutgoingDraft || draftQueueTask != nil || !pendingDraftActions.isEmpty {
            let sequenceBeforeDrain = draftMutationSequence
            if shouldEnqueueOutgoingDraft {
                enqueueCurrentDraftSave()
            } else {
                cancelDraftDebounceTask()
            }

            let drainedCleanly = await drainDraftQueue()
            guard openTransitionToken == expectedTransitionToken,
                  sessionGeneration == expectedGeneration else {
                return .superseded(flushed: drainedCleanly)
            }
            if !drainedCleanly {
                return .failed
            }
            if shouldEnqueueOutgoingDraft && draftMutationSequence == sequenceBeforeDrain {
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

        let nextVersion = lastAssignedDraftVersion == UInt64.max ? UInt64.max : lastAssignedDraftVersion + 1
        lastAssignedDraftVersion = nextVersion

        if let snapshot = inFlightSaveSnapshot,
           snapshot.generation == sessionGeneration,
           snapshot.documentID == active.documentID {
            if SourceTextCodec.utf8BytesEqual(text, snapshot.savedEditorText) {
                if !requiresPriorDraftCheckBeforePersist {
                    uneditedSaveDraftVersions[snapshot.saveID] = nextVersion
                }
            } else {
                uneditedSaveDraftVersions.removeValue(forKey: snapshot.saveID)
            }
        }

        let draft = EditorDraft(
            documentID: active.documentID,
            baseRawData: active.baseRawData,
            baseRevision: active.baseRevision,
            encodingProfile: active.encodingProfile,
            editedText: text,
            selection: Self.toCoreSelection(selection),
            version: nextVersion,
            createdAt: active.draftCreatedAt ?? now,
            updatedAt: now,
            baseFilesystemIdentity: active.baseFilesystemIdentity,
            relocatedFrom: active.relocatedFrom,
            schemaVersion: EditorDraft.currentSchemaVersion
        )

        let capturedSequence = draftMutationSequence
        enqueuedDraftSequence = max(enqueuedDraftSequence, capturedSequence)
        enqueueDraftAction(
            .save(
                draft: draft,
                generation: sessionGeneration,
                draftSequence: capturedSequence,
                requiresPriorDraftCheck: requiresPriorDraftCheckBeforePersist
            )
        )
    }

    private func enqueueDraftAction(_ action: DraftQueueAction) {
        switch action {
        case .save(let incomingDraft, let incomingGeneration, let incomingSequence, let incomingRequiresCheck):
            if let lastIndex = pendingDraftActions.indices.last,
               case .save(let queuedDraft, _, _, let queuedRequiresCheck) = pendingDraftActions[lastIndex],
               queuedDraft.documentID == incomingDraft.documentID {
                // Coalesce consecutive queued saves for the same document to bound IO work.
                pendingDraftActions[lastIndex] = .save(
                    draft: incomingDraft,
                    generation: incomingGeneration,
                    draftSequence: incomingSequence,
                    requiresPriorDraftCheck: queuedRequiresCheck || incomingRequiresCheck
                )
            } else {
                pendingDraftActions.append(action)
            }

        case .discard(let targetDocID, let upToVersion, let generation, let incomingRequiresCheck):
            // Prune queued (not yet started) saves for this document that this discard supersedes.
            pendingDraftActions.removeAll { queued in
                guard case .save(let queuedDraft, _, _, _) = queued,
                      queuedDraft.documentID == targetDocID else {
                    return false
                }
                return queuedDraft.version <= upToVersion
            }
            if let lastIndex = pendingDraftActions.indices.last,
               case .discard(let queuedDocID, let queuedUpTo, let queuedGeneration, let queuedRequiresCheck) = pendingDraftActions[lastIndex],
               queuedDocID == targetDocID {
                pendingDraftActions[lastIndex] = .discard(
                    documentID: targetDocID,
                    upToVersion: max(upToVersion, queuedUpTo),
                    generation: max(queuedGeneration, generation),
                    requiresPriorDraftCheck: queuedRequiresCheck || incomingRequiresCheck
                )
            } else {
                pendingDraftActions.append(action)
            }
        }

        startDraftQueueIfNeeded()
    }

    private func startDraftQueueIfNeeded() {
        guard draftQueueTask == nil, !pendingDraftActions.isEmpty else { return }
        draftQueueRunID &+= 1
        let myRunID = draftQueueRunID
        activeDraftQueueRunID = myRunID
        isDraftQueueRunning = true
        currentDraftQueueRunHadFailure = false

        draftQueueTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeDraftQueueRunID == myRunID {
                    self.activeDraftQueueRunID = nil
                    self.draftQueueTask = nil
                    self.isDraftQueueRunning = false
                }
            }
            while !self.pendingDraftActions.isEmpty {
                let action = self.pendingDraftActions.removeFirst()
                await self.executeDraftAction(action)
            }
        }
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
                    currentDraftQueueRunHadFailure = true
                    draftQueueFailureCount &+= 1
                    if generation == sessionGeneration && activeDocument?.documentID == draft.documentID {
                        if !hasQueuedSave(for: draft.documentID), enqueuedDraftSequence == draftSequence {
                            enqueuedDraftSequence = persistedDraftSequence
                        }
                        let message = "Could not save recovery draft (\(detail)). Your edits stay in memory until draft storage is available."
                        lastDraftPersistenceError = message
                        statusMessage = message
                        activeStatusBannerIsDraftError = true
                    }
                    return
                }
                let existingResult = await draftStore.loadResult(for: draft.documentID)
                switch existingResult {
                case .missing:
                    if generation == sessionGeneration && activeDocument?.documentID == draft.documentID {
                        requiresPriorDraftCheckBeforePersist = false
                    }
                case .loaded, .invalid:
                    currentDraftQueueRunHadFailure = true
                    draftQueueFailureCount &+= 1
                    if generation == sessionGeneration && activeDocument?.documentID == draft.documentID {
                        if !hasQueuedSave(for: draft.documentID), enqueuedDraftSequence == draftSequence {
                            enqueuedDraftSequence = persistedDraftSequence
                        }
                        let message = "Could not overwrite an existing recovery draft for “\(draft.documentID.relativePath)”. Save to disk or reopen to review the earlier draft."
                        lastDraftPersistenceError = message
                        statusMessage = message
                        activeStatusBannerIsDraftError = true
                    }
                    return
                }
            }
            do {
                let outcome = try await draftStore.save(draft)
                let isCurrent = (generation == sessionGeneration && activeDocument?.documentID == draft.documentID)
                switch outcome {
                case .saved(let savedDraft):
                    if isCurrent {
                        lastPersistedDraftVersion = max(lastPersistedDraftVersion ?? 0, savedDraft.version)
                        lastAssignedDraftVersion = max(lastAssignedDraftVersion, savedDraft.version)
                        if let snapshot = inFlightSaveSnapshot,
                           snapshot.generation == generation,
                           snapshot.documentID == savedDraft.documentID,
                           SourceTextCodec.utf8BytesEqual(text, snapshot.savedEditorText) {
                            uneditedSaveDraftVersions[snapshot.saveID] = max(
                                uneditedSaveDraftVersions[snapshot.saveID] ?? 0,
                                savedDraft.version
                            )
                        }
                        if hasUnsavedChanges {
                            persistedDraftSequence = max(persistedDraftSequence, draftSequence)
                        } else if conflict == nil && pendingRecoverableDraft == nil && !requiresPriorDraftCheckBeforePersist {
                            // User undid back to clean while our own verified save was in flight:
                            // clean up only the version we just persisted.
                            enqueueDraftAction(
                                .discard(
                                    documentID: savedDraft.documentID,
                                    upToVersion: savedDraft.version,
                                    generation: generation,
                                    requiresPriorDraftCheck: false
                                )
                            )
                        }
                        lastDraftPersistenceError = nil
                        if activeStatusBannerIsDraftError {
                            statusMessage = nil
                            activeStatusBannerIsDraftError = false
                        }
                    }
                case .ignoredStale(let currentVersion):
                    if isCurrent {
                        lastAssignedDraftVersion = max(lastAssignedDraftVersion, currentVersion)
                        if !hasQueuedSave(for: draft.documentID), enqueuedDraftSequence == draftSequence {
                            enqueuedDraftSequence = persistedDraftSequence
                        }
                        if hasUnsavedChanges, draftSequence == draftMutationSequence {
                            currentDraftQueueRunHadFailure = true
                            draftQueueFailureCount &+= 1
                            let message = "Could not save recovery draft because a newer draft version already exists on disk."
                            lastDraftPersistenceError = message
                            statusMessage = message
                            activeStatusBannerIsDraftError = true
                        }
                    }
                }
            } catch {
                currentDraftQueueRunHadFailure = true
                draftQueueFailureCount &+= 1
                if generation == sessionGeneration && activeDocument?.documentID == draft.documentID {
                    if !hasQueuedSave(for: draft.documentID), enqueuedDraftSequence == draftSequence {
                        enqueuedDraftSequence = persistedDraftSequence
                    }
                    let message = Self.userFacingDraftError(error, action: "save recovery draft")
                    lastDraftPersistenceError = message
                    statusMessage = message
                    activeStatusBannerIsDraftError = true
                }
            }

        case .discard(let targetDocID, let upToVersion, let generation, let actionRequiresPriorDraftCheck):
            let isCurrent = (generation == sessionGeneration && activeDocument?.documentID == targetDocID)
            if actionRequiresPriorDraftCheck
                || (isCurrent && (requiresPriorDraftCheckBeforePersist || pendingRecoverableDraft != nil)) {
                return
            }
            do {
                _ = try await draftStore.discard(for: targetDocID, upToVersion: upToVersion)
                if generation == sessionGeneration && activeDocument?.documentID == targetDocID {
                    if (lastPersistedDraftVersion ?? 0) <= upToVersion {
                        lastPersistedDraftVersion = nil
                    }
                }
            } catch {
                currentDraftQueueRunHadFailure = true
                draftQueueFailureCount &+= 1
                if generation == sessionGeneration && activeDocument?.documentID == targetDocID {
                    let message = Self.userFacingDraftError(error, action: "clean up draft")
                    lastDraftPersistenceError = message
                    statusMessage = message
                    activeStatusBannerIsDraftError = true
                }
            }
        }
    }

    private func drainDraftQueue() async -> Bool {
        if draftQueueTask == nil && !pendingDraftActions.isEmpty {
            startDraftQueueIfNeeded()
        }
        guard draftQueueTask != nil else {
            return true
        }

        let failuresBefore = draftQueueFailureCount
        var sawFailureInRun = false
        var lastAwaitedRunID: UInt64?

        while let running = draftQueueTask, let runID = activeDraftQueueRunID {
            if lastAwaitedRunID == runID {
                break
            }
            lastAwaitedRunID = runID
            if currentDraftQueueRunHadFailure {
                sawFailureInRun = true
            }
            await running.value
            if currentDraftQueueRunHadFailure {
                sawFailureInRun = true
            }
        }

        return !sawFailureInRun && draftQueueFailureCount == failuresBefore
    }

    private func hasQueuedSave(for documentID: DocumentID) -> Bool {
        pendingDraftActions.contains { action in
            if case .save(let draft, _, _, _) = action {
                return draft.documentID == documentID
            }
            return false
        }
    }

    @discardableResult
    private func pruneQueuedSaves(for documentID: DocumentID) -> Bool {
        let beforeCount = pendingDraftActions.count
        pendingDraftActions.removeAll { action in
            if case .save(let draft, _, _, _) = action {
                return draft.documentID == documentID
            }
            return false
        }
        return pendingDraftActions.count != beforeCount
    }

    private func pruneQueuedDraftActions(for documentID: DocumentID) {
        pendingDraftActions.removeAll { action in
            switch action {
            case .save(let draft, _, _, _):
                return draft.documentID == documentID
            case .discard(let targetDocID, _, _, _):
                return targetDocID == documentID
            }
        }
    }

    private func resumeDeferredDraftWorkAfterRename() {
        guard !isApplyingExternalRename,
              pendingRecoverableDraft == nil,
              !requiresPriorDraftCheckBeforePersist,
              hasUnsavedChanges,
              shouldEnqueueOutgoingDraft else {
            return
        }
        scheduleDebouncedDraftSave()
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
        let loadResult = await draftStore.loadResult(for: targetDocID)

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
            requiresPriorDraftCheckBeforePersist = false
        case .loaded, .invalid:
            applyDestinationRestoreState(
                for: targetDocID,
                baseRevision: currentActive.baseRevision,
                storageHealth: storageHealth,
                loadResult: loadResult,
                isAfterRename: false
            )
        }
    }

    private func applyDestinationRestoreState(
        for targetDocID: DocumentID,
        baseRevision currentBaseRevision: String,
        storageHealth: DraftStorageHealth,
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
            lastAssignedDraftVersion = max(lastAssignedDraftVersion, existingDraft.version)
            lastPersistedDraftVersion = nil
            requiresPriorDraftCheckBeforePersist = true
            lastDraftPersistenceError = nil
            statusMessage = isAfterRename
                ? "File moved to \(targetDocID.relativePath), which already has a saved recovery draft. Recover or discard it before editing."
                : "An earlier saved recovery draft for “\(targetDocID.relativePath)” is available. Recover or discard it before editing."
            activeStatusBannerIsDraftError = false

        case .invalid(let reason):
            if Self.isBlockedDraftStorageOutcome(storageHealth: storageHealth, invalidReason: reason),
               case .blocked(let detail) = storageHealth {
                pendingRecoverableDraft = nil
                draftRecovery = nil
                isEditable = true
                lastPersistedDraftVersion = nil
                requiresPriorDraftCheckBeforePersist = true
                let message = "Could not access recovery drafts storage (\(detail)). Edits stay in memory until draft storage is available."
                lastDraftPersistenceError = message
                statusMessage = message
                activeStatusBannerIsDraftError = true
                return
            }

            pendingRecoverableDraft = .invalid(
                sourceDocumentID: targetDocID,
                reason: reason
            )
            draftRecovery = EditorDraftRecoveryState(
                summary: Self.invalidDraftSummary(reason),
                draftSavedAt: nil,
                draftByteCount: nil,
                canRecover: false,
                canDiscard: true
            )
            isEditable = false
            lastPersistedDraftVersion = nil
            requiresPriorDraftCheckBeforePersist = true
            lastDraftPersistenceError = nil
            statusMessage = isAfterRename
                ? "File moved to \(targetDocID.relativePath), which has an unreadable saved draft. Discard it before editing."
                : Self.invalidDraftSummary(reason)
            activeStatusBannerIsDraftError = false

        case .missing:
            break
        }
    }

    // MARK: - Private State & Validation Helpers

    private func advanceGenerationAndResetActiveState(clearStatusMessage: Bool) -> UInt64 {
        cancelDraftDebounceTask()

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
        draftMutationSequence = 0
        enqueuedDraftSequence = 0
        persistedDraftSequence = 0
        lastAssignedDraftVersion = 0
        lastPersistedDraftVersion = nil
        draftRecovery = nil
        conflict = nil
        saveState = .clean
        requiresPriorDraftCheckBeforePersist = false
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
        isApplyingProgrammaticState = true
        text = newText
        selection = Self.clampSelection(newSelection, in: newText)
        isApplyingProgrammaticState = false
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

    private static func isBlockedDraftStorageOutcome(
        storageHealth: DraftStorageHealth,
        invalidReason: EditorDraftInvalidReason
    ) -> Bool {
        if case .blocked = storageHealth, case .unreadableFile = invalidReason {
            return true
        }
        return false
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
                let message = "Could not access recovery drafts storage (\(detail)). Edits stay in memory until draft storage is available."
                lastDraftPersistenceError = message
                statusMessage = message
                activeStatusBannerIsDraftError = true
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
                let message = "Could not verify recovery drafts storage (\(detail))."
                lastDraftPersistenceError = message
                statusMessage = message
                activeStatusBannerIsDraftError = true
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
                let message = "Could not verify recovery drafts storage (\(detail))."
                lastDraftPersistenceError = message
                statusMessage = message
                activeStatusBannerIsDraftError = true
            }
            return true

        case .invalidRecord(let reason):
            if Self.isBlockedDraftStorageOutcome(storageHealth: storageHealth, invalidReason: reason),
               case .blocked(let detail) = storageHealth {
                pendingRecoverableDraft = nil
                draftRecovery = nil
                let message = "Could not access recovery drafts storage (\(detail)). Edits stay in memory until draft storage is available."
                lastDraftPersistenceError = message
                statusMessage = message
                activeStatusBannerIsDraftError = true
                return false
            }

            pendingRecoverableDraft = .invalid(
                sourceDocumentID: invalidRecordSourceID,
                reason: reason
            )
            draftRecovery = EditorDraftRecoveryState(
                summary: Self.invalidDraftSummary(reason),
                draftSavedAt: nil,
                draftByteCount: nil,
                canRecover: false,
                canDiscard: true
            )
            return true
        }
    }

    private static func pendingRecoveryEditBlockedMessage(for pending: PendingRecoverableDraft) -> String {
        switch pending {
        case .valid:
            return "Recover or discard the saved draft before editing this document."
        case .invalid:
            return "Discard the unreadable saved draft before editing this document."
        }
    }

    private static func makeRecoveryState(
        for draft: EditorDraft,
        relocatedFrom: DocumentID?,
        diskRelation: EditorDraftDiskRelation
    ) -> EditorDraftRecoveryState {
        let baseSummary: String
        if let relocatedFrom {
            baseSummary = "An unsaved draft from “\(relocatedFrom.relativePath)” was kept safely."
        } else {
            baseSummary = "An unsaved draft from an earlier edit was kept safely."
        }

        let summary: String
        switch diskRelation {
        case .matchesBase:
            summary = baseSummary
        case .externallyModified:
            summary = "\(baseSummary) The file also changed on disk — recover to compare both versions."
        case .missingOnDisk:
            summary = "\(baseSummary) The file is no longer on disk."
        }

        return EditorDraftRecoveryState(
            summary: summary,
            draftSavedAt: draft.updatedAt,
            draftByteCount: draft.editedText.utf8.count,
            canRecover: true,
            canDiscard: true
        )
    }

    private static func invalidDraftSummary(_ reason: EditorDraftInvalidReason) -> String {
        switch reason {
        case .nonRegularFile:
            return "A saved draft file could not be loaded because it is not a regular file."
        case .fileTooLarge:
            return "A saved draft file exceeded the safe recovery size limit and cannot be loaded."
        case .unsupportedSchemaVersion:
            return "A saved draft uses a newer format and cannot be recovered in this version."
        case .unreadableFile(let detail):
            return "A saved draft file could not be read (\(detail)). Discard it before editing, or restore access and reopen."
        case .corruptedJSON, .invalidDocumentID, .documentIDMismatch, .invalidVersion, .baseRevisionMismatch, .invalidBaseUTF8:
            return "A saved draft file was corrupted and could not be recovered. You can discard it safely."
        }
    }

    private static func userFacingDraftError(_ error: Error, action: String) -> String {
        if let draftError = error as? EditorDraftStoreError {
            switch draftError {
            case .invalidDraft:
                return "Could not \(action): draft data failed integrity validation."
            case .unsafeStorageDirectory:
                return "Could not \(action): drafts storage directory is not a safe directory."
            case .unsafeTargetFile:
                return "Could not \(action): draft file slot is not a regular file."
            case .persistenceFailed(let operation, let detail):
                return "Could not \(action) (\(operation): \(detail))."
            }
        }
        return "Could not \(action): \(error.localizedDescription)"
    }

    private static func paneDocumentKey(for documentID: DocumentID) -> String {
        "\(documentID.libraryID.uuidString)::\(documentID.relativePath)"
    }

    private static func deriveTitle(from document: LoadedDocument) -> String {
        if let firstH1 = document.outline.first(where: { $0.level == 1 }),
           !firstH1.title.isEmpty {
            return firstH1.title
        }
        return fallbackTitle(for: document.id)
    }

    private static func fallbackTitle(for documentID: DocumentID) -> String {
        let baseName = (documentID.fileName as NSString).deletingPathExtension
        return baseName.isEmpty ? documentID.fileName : baseName
    }

    private static func shortRevision(_ revision: String) -> String {
        String(revision.prefix(8))
    }

    private static func lineEndingLabel(for profile: SourceEncodingProfile) -> String {
        let ending: String
        if profile.hasMixedLineEndings {
            ending = "Mixed"
        } else {
            switch profile.preferredLineEnding {
            case .lf: ending = "LF"
            case .crlf: ending = "CRLF"
            case .cr: ending = "CR"
            }
        }
        return profile.hasUTF8BOM ? "BOM · \(ending)" : ending
    }

    /// Interoperable selection helpers compatible with both duplicate and unified `EditorSelection` types.
    private static func clampSelection(_ selection: EditorSelection, in text: String) -> EditorSelection {
        let safe = UTF16TextUtilities.safeRange(selection.nsRange, in: text as NSString)
        return EditorSelection(location: safe.location, length: safe.length)
    }

    private static func toCoreSelection(_ selection: EditorSelection) -> NeonInkCore.EditorSelection {
        NeonInkCore.EditorSelection(location: selection.location, length: selection.length)
    }

    private static func fromCoreSelection(_ selection: NeonInkCore.EditorSelection) -> EditorSelection {
        EditorSelection(location: selection.location, length: selection.length)
    }
}
