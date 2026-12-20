import Foundation
import NeonInkCore
import Observation

/// Thin `@MainActor @Observable` coordinator connecting `MarkdownEditorSession`
/// to `AppStore` lifecycle events, `PassageSelectionController`, and `EditorPane`.
@MainActor
@Observable
public final class AppEditorController {
    // MARK: - Removal Safety

    /// Describes why removing a library would risk losing active, saving, pending-close,
    /// or unpersisted editor work.
    public enum LibraryRemovalBlocker: Equatable, Sendable {
        case activeUnsavedEdits(DocumentID)
        case saveInFlight(DocumentID)
        case pendingClose(DocumentID)
        case unpersistedClosedBuffer(DocumentID)
        case editorOperationInFlight(DocumentID)

        public var documentID: DocumentID {
            switch self {
            case .activeUnsavedEdits(let docID),
                 .saveInFlight(let docID),
                 .pendingClose(let docID),
                 .unpersistedClosedBuffer(let docID),
                 .editorOperationInFlight(let docID):
                return docID
            }
        }

        public func warningMessage(forLibraryName libraryName: String) -> String {
            let fileName = documentID.fileName
            switch self {
            case .activeUnsavedEdits:
                return "Could not remove “\(libraryName)” because “\(fileName)” has unsaved edits in the editor. Save or discard your edits before removing this library."
            case .saveInFlight:
                return "Could not remove “\(libraryName)” while “\(fileName)” is still saving. Wait for the save to finish, then try again."
            case .pendingClose:
                return "Could not remove “\(libraryName)” while unsaved edits for “\(fileName)” are still finishing draft persistence. Try again once it completes."
            case .unpersistedClosedBuffer:
                return "Could not remove “\(libraryName)” because unsaved edits for “\(fileName)” could not be saved as a recovery draft and are only held in memory. Reopen “\(fileName)” to save or copy them first."
            case .editorOperationInFlight:
                return "Could not remove “\(libraryName)” while an editor action for “\(fileName)” is still in progress. Try again once it finishes."
            }
        }
    }

    // MARK: - Observable State

    /// Whether the Markdown source editor is actively presented for the current document.
    public private(set) var isEditing: Bool = false

    /// Document whose unsaved in-memory buffer remained open because closing/flushing failed.
    public private(set) var unpersistedBufferDocumentID: DocumentID?

    /// User-facing failure message from the latest failed close that retained edits in memory.
    public private(set) var unpersistedBufferErrorMessage: String?

    /// True when `session` still holds unsaved in-memory edits whose close/draft flush failed.
    public var hasUnpersistedBuffer: Bool {
        activeUnpersistedDocumentID != nil
    }

    /// Whether the currently loaded document is eligible to open in the Markdown source editor.
    public var canBeginEditing: Bool {
        guard let store else { return false }
        if let currentDocID = store.currentDocumentID,
           activeUnpersistedDocumentID == currentDocID {
            return true
        }
        return eligibleEditingTarget(in: store) != nil
    }

    /// True when pending draft writes, queued session closes, or in-flight saves should flush before quit.
    public var needsDraftFlush: Bool {
        pendingCloseCount > 0
            || activeExternalRenameCount > 0
            || isReturningToReader
            || isSaveInFlight
            || hasUnpersistedBuffer
            || session.needsFlushBeforeQuit
            || (session.isOpen && session.saveState.isSaving)
    }

    /// True when the active document has a pending recoverable draft, either inside the open
    /// editor session or waiting on disk while viewing the document in the reader.
    public var hasRecoverableDraft: Bool {
        guard let currentDocID = store?.currentDocumentID else {
            return session.isOpen && (isEditing ? session.hasRecoverableDraft : (session.draftRecovery?.canRecover == true))
        }
        if session.isOpen, session.documentID == currentDocID {
            if isEditing {
                return session.hasRecoverableDraft
            }
            return (session.draftRecovery?.canRecover == true) || activeUnpersistedDocumentID == currentDocID
        }
        return readerRecoverableDraftDocumentID == currentDocID
    }

    /// LF-normalized Markdown source text bound directly to `EditorPane`.
    public var text: String {
        get { session.text }
        set {
            guard isEditing, session.isOpen else { return }
            if let libraryID = session.documentID?.libraryID {
                recentDraftQueueLibraryIDs.insert(libraryID)
            }
            session.updateText(newValue)
        }
    }

    /// UTF-16 selection range bound directly to `EditorPane`.
    public var selection: NeonInkCore.EditorSelection {
        get { session.selection }
        set {
            guard isEditing, session.isOpen else { return }
            session.updateSelection(newValue)
        }
    }

    /// Current presentation snapshot for `EditorPane`, or `nil` when not actively editing.
    public var paneState: EditorPaneState? {
        guard isEditing, session.isOpen else { return nil }
        return session.paneState
    }

    /// Action callbacks wired from `EditorPane` to this controller and `MarkdownEditorSession`.
    public var paneActions: EditorPaneActions {
        EditorPaneActions(
            onSave: { [weak self] in
                self?.save()
            },
            onReturnToReader: { [weak self] offset in
                self?.returnToReader(sourceUTF16Offset: offset)
            },
            onRecoverDraft: { [weak self] in
                self?.recoverDraft()
            },
            onDiscardDraft: { [weak self] in
                self?.discardDraft()
            },
            onSaveAfterConflictReview: { [weak self] in
                self?.saveAfterConflictReview()
            },
            onUseDiskVersion: { [weak self] in
                self?.useDiskVersion()
            },
            onDismissStatusMessage: { [weak self] in
                self?.dismissStatusMessage()
            }
        )
    }

    // MARK: - Private State

    private struct PendingReaderJump {
        let documentID: DocumentID
        let target: PassageParagraphJumpTarget
        let expectedRevision: String?
        let expectedDocumentURL: URL?
    }

    private struct SuppressedFallbackRename: Equatable {
        let from: DocumentID
        let to: DocumentID
    }

    private var readerRecoverableDraftDocumentID: DocumentID?
    private var pendingCloseCount: Int = 0
    private var activeExternalRenameCount: Int = 0
    private var isReturningToReader: Bool = false
    private var isSaveInFlight: Bool = false

    @ObservationIgnored private weak var store: AppStore?
    @ObservationIgnored let session: MarkdownEditorSession

    @ObservationIgnored private var controllerGeneration: UInt64 = 0
    @ObservationIgnored private var draftProbeGeneration: UInt64 = 0
    @ObservationIgnored private var openRequestToken: UInt64 = 0
    @ObservationIgnored private var pendingCloseToken: UInt64 = 0
    @ObservationIgnored private var returnRequestToken: UInt64 = 0
    @ObservationIgnored private var saveActionToken: UInt64 = 0
    @ObservationIgnored private var draftActionToken: UInt64 = 0
    @ObservationIgnored private var renameTaskToken: UInt64 = 0
    @ObservationIgnored private var externalRenameTaskToken: UInt64 = 0
    @ObservationIgnored private var identityRefreshToken: UInt64 = 0
    @ObservationIgnored private var openingDocumentID: DocumentID?
    @ObservationIgnored private var activeOpenLibraryID: UUID?
    @ObservationIgnored private var savingDocumentID: DocumentID?
    @ObservationIgnored private var returningDocumentID: DocumentID?
    @ObservationIgnored private var draftActionDocumentID: DocumentID?
    @ObservationIgnored private var pendingRenameTargetID: DocumentID?
    @ObservationIgnored private var pendingReaderJump: PendingReaderJump?
    @ObservationIgnored private var activeLibraryRootPath: String?
    @ObservationIgnored private var activeDocumentFilesystemIdentity: FilesystemIdentity?
    @ObservationIgnored private var suppressedFallbackRename: SuppressedFallbackRename?
    @ObservationIgnored private var pendingCloseDocuments: [UInt64: DocumentID] = [:]
    @ObservationIgnored private var activeExternalRenameDocuments: [UInt64: DocumentID] = [:]
    @ObservationIgnored private var recentDraftQueueLibraryIDs: Set<UUID> = []

    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var renameTask: Task<Void, Never>?
    @ObservationIgnored private var externalRenameTask: Task<Bool, Never>?
    @ObservationIgnored private var returnTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var draftActionTask: Task<Void, Never>?
    @ObservationIgnored private var draftProbeTask: Task<Void, Never>?
    @ObservationIgnored private var identityRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var pendingCloseTask: Task<Bool, Never>?

    // MARK: - Initialization

    public convenience init(store: AppStore) {
        self.init(
            store: store,
            session: MarkdownEditorSession(
                stateURL: store.persistence.fileURL,
                draftStore: store.editorDraftStore
            )
        )
    }

    init(store: AppStore, session: MarkdownEditorSession) {
        self.store = store
        self.session = session
        configureSessionCallbacks()
    }

    isolated deinit {
        openTask?.cancel()
        refreshTask?.cancel()
        renameTask?.cancel()
        returnTask?.cancel()
        draftProbeTask?.cancel()
        identityRefreshTask?.cancel()
    }

    // MARK: - AppStore Lifecycle Hooks

    /// Called synchronously when `AppStore` is about to switch away from or clear the active document.
    /// Flushes any dirty draft durably and exits editing without losing edits.
    public func documentWillChange() {
        draftProbeGeneration &+= 1
        draftProbeTask?.cancel()
        draftProbeTask = nil
        readerRecoverableDraftDocumentID = nil
        if pendingReaderJump != nil {
            pendingReaderJump = nil
            store?.passageSelection.cancelPendingParagraphJump()
        }

        if isPreservingFailedOrPendingClose {
            return
        }

        if isEditing || session.isOpen || openingDocumentID != nil || isReturningToReader {
            closeEditorPreservingDraft(cancelReturnTask: true)
        } else {
            controllerGeneration &+= 1
            refreshTask?.cancel()
            refreshTask = nil
            renameTaskToken &+= 1
            renameTask?.cancel()
            renameTask = nil
            pendingRenameTargetID = nil
            suppressedFallbackRename = nil
            activeDocumentFilesystemIdentity = nil
            identityRefreshTask?.cancel()
            identityRefreshTask = nil
        }
    }

    /// Called synchronously when `AppStore` loads a document or refreshes the currently open document.
    /// Preserves the active editor when the same document reloads and probes pending recoverable drafts in reader mode.
    public func documentDidLoad() {
        guard let store else { return }

        if let currentDocID = store.currentDocumentID,
           !isEditing,
           pendingCloseTask == nil,
           activeUnpersistedDocumentID == currentDocID {
            restoreUnpersistedEditor(for: currentDocID, in: store, notifyBanner: true)
            if let loaded = store.loadedDocument, loaded.id == currentDocID {
                scheduleExternalRefresh(for: loaded.id, currentRevision: loaded.contentRevision)
            }
            return
        }

        guard let currentDocID = store.currentDocumentID,
              let loaded = store.loadedDocument,
              loaded.id == currentDocID else {
            draftProbeGeneration &+= 1
            draftProbeTask?.cancel()
            draftProbeTask = nil
            readerRecoverableDraftDocumentID = nil
            if !isPreservingFailedOrPendingClose,
               isEditing || session.isOpen || openingDocumentID != nil {
                closeEditorPreservingDraft(cancelReturnTask: true)
            }
            return
        }

        if isEditing {
            if session.documentID == loaded.id {
                scheduleExternalRefresh(for: loaded.id, currentRevision: loaded.contentRevision)
                return
            }
            if pendingRenameTargetID == loaded.id {
                return
            }
            closeEditorPreservingDraft(cancelReturnTask: true)
        } else if let openingID = openingDocumentID {
            if openingID == loaded.id {
                return
            }
            closeEditorPreservingDraft(cancelReturnTask: true)
        }

        probeRecoverableDraftForReader(document: loaded)

        if let pending = pendingReaderJump {
            if pending.documentID == loaded.id {
                if pending.expectedRevision == nil || pending.expectedRevision == loaded.contentRevision {
                    pendingReaderJump = nil
                    store.passageSelection.scheduleJumpToRenderedParagraph(
                        pending.target,
                        expectedRevision: pending.expectedRevision,
                        expectedDocumentURL: pending.expectedDocumentURL ?? loaded.fileURL
                    )
                }
            } else {
                pendingReaderJump = nil
            }
        }
    }

    /// Called synchronously when a library goes offline, is removed, reconnects, reconciles, or updates exclusions.
    public func libraryDidChange(_ libraryID: UUID) {
        guard let store else { return }

        let activeEditingID = session.documentID ?? openingDocumentID
        if let activeEditingID, activeEditingID.libraryID == libraryID {
            let retainingUnpersisted = !isEditing && activeUnpersistedDocumentID == activeEditingID

            guard let liveLibrary = store.library(for: libraryID) else {
                if readerRecoverableDraftDocumentID?.libraryID == libraryID {
                    readerRecoverableDraftDocumentID = nil
                }
                if !retainingUnpersisted {
                    closeEditorPreservingDraft(cancelReturnTask: true)
                }
                return
            }

            if store.offlineLibraryIDs.contains(libraryID) {
                if readerRecoverableDraftDocumentID?.libraryID == libraryID {
                    readerRecoverableDraftDocumentID = nil
                }
                if isEditing, session.documentID == activeEditingID {
                    scheduleOfflineFlushAndRefresh(for: activeEditingID)
                } else if !retainingUnpersisted {
                    closeEditorPreservingDraft(cancelReturnTask: true)
                }
                return
            }

            if LibraryFileSystem.isPathExcluded(
                relativePath: activeEditingID.relativePath,
                exclusions: liveLibrary.exclusions,
                isDirectory: false
            ) {
                let hadUnsaved = session.hasUnsavedChanges
                if readerRecoverableDraftDocumentID == activeEditingID {
                    readerRecoverableDraftDocumentID = nil
                }
                if !retainingUnpersisted {
                    let closedBanner = hadUnsaved
                        ? "Closed editor because “\(activeEditingID.relativePath)” is now excluded by library settings. Your unsaved draft was kept safely."
                        : "Closed editor because “\(activeEditingID.relativePath)” is now excluded by library settings."
                    closeEditorPreservingDraft(cancelReturnTask: true, onClosedBanner: closedBanner)
                }
                return
            }

            if let recordedRoot = activeLibraryRootPath, recordedRoot != liveLibrary.rootPath {
                if !retainingUnpersisted {
                    closeEditorPreservingDraft(cancelReturnTask: true)
                }
                return
            }

            if isEditing,
               let sessionDocID = session.documentID,
               sessionDocID.libraryID == libraryID {
                if let currentDocID = store.currentDocumentID,
                   currentDocID.libraryID == libraryID,
                   currentDocID != sessionDocID {
                    if let suppressed = suppressedFallbackRename,
                       suppressed.from == sessionDocID,
                       suppressed.to == currentDocID {
                        suppressedFallbackRename = nil
                    } else if !activeExternalRenameDocuments.values.contains(where: { $0.libraryID == libraryID }) {
                        scheduleVerifiedExternalRenameIfMoved(
                            from: sessionDocID,
                            to: currentDocID,
                            in: liveLibrary
                        )
                    }
                } else {
                    suppressedFallbackRename = nil
                    scheduleExternalRefresh(for: sessionDocID, currentRevision: nil)
                }
            }
            return
        }

        if let currentDocID = store.currentDocumentID, currentDocID.libraryID == libraryID {
            if let loaded = store.loadedDocument,
               loaded.id == currentDocID,
               eligibleEditingTarget(in: store) != nil {
                probeRecoverableDraftForReader(document: loaded)
            } else {
                draftProbeGeneration &+= 1
                draftProbeTask?.cancel()
                draftProbeTask = nil
                readerRecoverableDraftDocumentID = nil
            }
        } else if readerRecoverableDraftDocumentID?.libraryID == libraryID {
            readerRecoverableDraftDocumentID = nil
        }
    }

    // MARK: - Removal & Unpersisted Buffer Safety

    /// Returns a non-nil blocker when removing `libraryID` would silently drop active, saving,
    /// pending-close, or unpersisted editor work, or race an in-flight editor write.
    public func libraryRemovalBlocker(for libraryID: UUID) -> LibraryRemovalBlocker? {
        if isSaveInFlight || session.saveState.isSaving {
            if let docID = savingDocumentID ?? session.documentID, docID.libraryID == libraryID {
                return .saveInFlight(docID)
            }
        }

        if let pendingCloseDoc = pendingCloseDocuments.values.first(where: { $0.libraryID == libraryID }) {
            return .pendingClose(pendingCloseDoc)
        }

        if let retainedID = activeUnpersistedDocumentID, retainedID.libraryID == libraryID {
            return .unpersistedClosedBuffer(retainedID)
        }

        if session.isOpen,
           let sessionDocID = session.documentID,
           sessionDocID.libraryID == libraryID,
           sessionHasCriticalUnsavedState {
            return .activeUnsavedEdits(sessionDocID)
        }

        if isReturningToReader,
           let docID = returningDocumentID ?? session.documentID,
           docID.libraryID == libraryID {
            return .editorOperationInFlight(docID)
        }

        if let activeExternalRenameDoc = activeExternalRenameDocuments.values.first(where: { $0.libraryID == libraryID }) {
            return .editorOperationInFlight(activeExternalRenameDoc)
        }

        if renameTask != nil,
           let docID = pendingRenameTargetID ?? session.documentID,
           docID.libraryID == libraryID {
            return .editorOperationInFlight(docID)
        }

        if draftActionTask != nil,
           let docID = draftActionDocumentID ?? session.documentID,
           docID.libraryID == libraryID {
            return .editorOperationInFlight(docID)
        }

        return nil
    }

    /// Re-surfaces an unsaved in-memory editor buffer that could not be persisted during a previous
    /// navigation or close, navigating back to its document when still registered.
    @discardableResult
    public func recoverUnpersistedBuffer() -> Bool {
        guard let retainedID = activeUnpersistedDocumentID,
              let store else {
            return false
        }

        if store.currentDocumentID != retainedID {
            guard store.library(for: retainedID.libraryID) != nil else {
                return false
            }
            store.openDocument(retainedID, recordHistory: true, userInitiated: true)
        }

        restoreUnpersistedEditor(for: retainedID, in: store, notifyBanner: true)
        return true
    }

    /// Waits for any remaining editor tasks targeting `libraryID` to finish before `AppStore`
    /// purges M4 stores so late closes or draft writes cannot repopulate removed-library data.
    public func settlePendingWork(forLibraryID libraryID: UUID) async {
        if openingDocumentID?.libraryID == libraryID || activeOpenLibraryID == libraryID,
           let task = openTask {
            await task.value
        }
        if returningDocumentID?.libraryID == libraryID, let task = returnTask {
            await task.value
        }
        if pendingRenameTargetID?.libraryID == libraryID || session.documentID?.libraryID == libraryID,
           let task = renameTask {
            await task.value
        }
        if savingDocumentID?.libraryID == libraryID, let task = saveTask {
            await task.value
        }
        if draftActionDocumentID?.libraryID == libraryID, let task = draftActionTask {
            await task.value
        }
        if session.documentID?.libraryID == libraryID, let task = refreshTask {
            await task.value
        }

        while let extRenameTask = externalRenameTask,
              activeExternalRenameDocuments.values.contains(where: { $0.libraryID == libraryID }) {
            let seenToken = externalRenameTaskToken
            _ = await extRenameTask.value
            if externalRenameTaskToken == seenToken {
                break
            }
        }

        while let closeTask = pendingCloseTask,
              pendingCloseDocuments.values.contains(where: { $0.libraryID == libraryID }) {
            let seenToken = pendingCloseToken
            _ = await closeTask.value
            if pendingCloseToken == seenToken {
                break
            }
        }

        if session.isOpen,
           session.documentID?.libraryID == libraryID,
           !sessionHasCriticalUnsavedState {
            _ = await session.close()
        }

        if session.needsFlushBeforeQuit,
           !session.isOpen
           || session.documentID?.libraryID == libraryID
           || recentDraftQueueLibraryIDs.contains(libraryID) {
            _ = await session.flushDraft()
        }

        recentDraftQueueLibraryIDs.remove(libraryID)
    }

    // MARK: - Editing Actions

    /// Opens the currently loaded eligible Markdown document in `MarkdownEditorSession`.
    public func beginEditing() {
        guard let store else { return }

        if let currentDocID = store.currentDocumentID,
           activeUnpersistedDocumentID == currentDocID,
           pendingCloseTask == nil {
            if !isEditing {
                restoreUnpersistedEditor(for: currentDocID, in: store, notifyBanner: true)
                if let loaded = store.loadedDocument, loaded.id == currentDocID {
                    scheduleExternalRefresh(for: loaded.id, currentRevision: loaded.contentRevision)
                }
            }
            return
        }

        guard let target = eligibleEditingTarget(in: store) else { return }

        if isEditing, session.documentID == target.document.id {
            return
        }
        if openingDocumentID == target.document.id, openTask != nil {
            return
        }

        controllerGeneration &+= 1
        let myGeneration = controllerGeneration
        openRequestToken &+= 1
        let myOpenToken = openRequestToken
        openingDocumentID = target.document.id
        activeOpenLibraryID = target.library.id
        pendingReaderJump = nil
        openTask?.cancel()
        refreshTask?.cancel()
        refreshTask = nil
        renameTask?.cancel()
        renameTask = nil
        pendingRenameTargetID = nil

        let priorReturn = returnTask
        let loadedDocument = target.document
        let library = target.library

        openTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.openRequestToken == myOpenToken {
                    self.activeOpenLibraryID = nil
                    self.openTask = nil
                }
            }
            if let priorReturn {
                await priorReturn.value
            }
            var awaitedCloseResult: Bool?
            if let self, let currentClose = self.pendingCloseTask {
                awaitedCloseResult = await currentClose.value
            }

            guard let self,
                  !Task.isCancelled,
                  self.controllerGeneration == myGeneration else {
                return
            }

            guard let store = self.store,
                  store.currentDocumentID == loadedDocument.id else {
                self.openingDocumentID = nil
                return
            }

            if self.session.isOpen,
               self.session.documentID == loadedDocument.id,
               self.sessionHasCriticalUnsavedState {
                self.openingDocumentID = nil
                self.restoreUnpersistedEditor(
                    for: loadedDocument.id,
                    in: store,
                    notifyBanner: !self.isEditing
                )
                self.scheduleExternalRefresh(
                    for: loadedDocument.id,
                    currentRevision: loadedDocument.contentRevision
                )
                return
            }

            if self.session.isOpen,
               let blockingDocID = self.session.documentID,
               blockingDocID != loadedDocument.id,
               self.sessionHasCriticalUnsavedState {
                let flushedNow: Bool
                if awaitedCloseResult == false {
                    flushedNow = false
                } else {
                    flushedNow = await self.session.close()
                }
                guard !Task.isCancelled,
                      self.controllerGeneration == myGeneration else {
                    return
                }
                if flushedNow && !self.session.isOpen {
                    self.clearUnpersistedBufferTracking()
                } else if self.session.isOpen, let stillBlockingID = self.session.documentID {
                    let detail = self.failureDetail(for: stillBlockingID)
                    self.unpersistedBufferDocumentID = stillBlockingID
                    self.unpersistedBufferErrorMessage = detail
                    self.openingDocumentID = nil
                    self.isEditing = false
                    store.showBanner(
                        "Cannot edit “\(loadedDocument.id.fileName)” while unsaved edits in “\(stillBlockingID.fileName)” cannot be saved as a recovery draft: \(detail) Return to “\(stillBlockingID.fileName)” to save or copy your edits first.",
                        kind: .warning
                    )
                    return
                }
            }

            guard self.eligibleEditingTarget(in: store)?.document.id == loadedDocument.id else {
                self.openingDocumentID = nil
                return
            }

            self.recentDraftQueueLibraryIDs.insert(loadedDocument.id.libraryID)
            let result = await self.session.open(
                document: loadedDocument,
                in: library
            )

            guard !Task.isCancelled,
                  self.controllerGeneration == myGeneration else {
                return
            }

            let openedIdentity: FilesystemIdentity?
            if case .opened = result {
                let openedURL = loadedDocument.fileURL
                openedIdentity = await Task.detached(priority: .utility) {
                    LibraryFileSystem.fileIdentity(of: openedURL)
                }.value
            } else {
                openedIdentity = nil
            }

            guard !Task.isCancelled,
                  self.controllerGeneration == myGeneration else {
                return
            }

            self.openingDocumentID = nil

            guard let liveStore = self.store,
                  liveStore.currentDocumentID == loadedDocument.id else {
                if case .opened = result {
                    self.closeEditorPreservingDraft(cancelReturnTask: false)
                }
                return
            }

            switch result {
            case .opened:
                self.clearUnpersistedBufferTracking()
                self.activeLibraryRootPath = library.rootPath
                self.activeDocumentFilesystemIdentity = openedIdentity
                self.suppressedFallbackRename = nil
                self.readerRecoverableDraftDocumentID = nil
                self.isEditing = true
            case .rejected(let rejection):
                self.activeLibraryRootPath = nil
                self.activeDocumentFilesystemIdentity = nil
                self.isEditing = false
                liveStore.showBanner(rejection.userFacingMessage, kind: .warning)
            case .superseded:
                break
            }
        }
    }

    /// Flushes any pending draft and returns to the rendered Markdown paragraph at the current cursor.
    public func returnToReader() {
        returnToReader(sourceUTF16Offset: nil)
    }

    /// Saves the active Markdown document atomically via `MarkdownEditorSession` (never overwrites an active conflict).
    public func save() {
        guard isEditing,
              session.isOpen,
              session.conflict == nil,
              !isSaveInFlight,
              !session.saveState.isSaving else {
            return
        }

        let myGeneration = controllerGeneration
        saveActionToken &+= 1
        let mySaveToken = saveActionToken
        isSaveInFlight = true
        savingDocumentID = session.documentID
        if let libraryID = session.documentID?.libraryID {
            recentDraftQueueLibraryIDs.insert(libraryID)
        }

        saveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.saveActionToken == mySaveToken {
                    self.isSaveInFlight = false
                    self.savingDocumentID = nil
                    self.saveTask = nil
                }
            }
            guard self.controllerGeneration == myGeneration else { return }
            _ = await self.session.save()
        }
    }

    /// Guarantees all pending drafts, queued session closes, and in-flight saves settle cleanly.
    /// Returns `true` when every draft write persisted without error.
    @discardableResult
    public func flushPendingDraft() async -> Bool {
        var allFlushed = true

        if let activeReturn = returnTask {
            await activeReturn.value
        }
        if let activeRename = renameTask {
            await activeRename.value
        }
        while let extRenameTask = externalRenameTask {
            let seenToken = externalRenameTaskToken
            _ = await extRenameTask.value
            if externalRenameTaskToken == seenToken {
                break
            }
        }
        if let activeSave = saveTask {
            await activeSave.value
        }

        while let closeTask = pendingCloseTask {
            let seenToken = pendingCloseToken
            let closeOK = await closeTask.value
            allFlushed = allFlushed && closeOK
            if pendingCloseToken == seenToken {
                break
            }
        }

        let sessionOK = await session.prepareForQuit()
        if allFlushed && sessionOK && !session.isOpen {
            clearUnpersistedBufferTracking()
        }
        return allFlushed && sessionOK
    }

    // MARK: - Private Session Callbacks & Pane Actions

    private func configureSessionCallbacks() {
        session.onSaveCompleted = { [weak self] completion in
            MainActor.assumeIsolated {
                self?.handleSaveCompleted(completion)
            }
        }
        session.onReturnToReader = { [weak self] request in
            MainActor.assumeIsolated {
                self?.handleReturnToReaderRequest(request)
            }
        }
    }

    private func handleSaveCompleted(_ completion: MarkdownEditorSaveCompletion) {
        if !completion.hasRemainingUnsavedChanges {
            if readerRecoverableDraftDocumentID == completion.documentID {
                readerRecoverableDraftDocumentID = nil
            }
            if unpersistedBufferDocumentID == completion.documentID {
                clearUnpersistedBufferTracking()
            }
        }
        if session.documentID == completion.documentID,
           let library = store?.library(for: completion.documentID.libraryID) {
            refreshActiveDocumentFilesystemIdentity(for: completion.documentID, in: library)
        }
        store?.reloadAfterHumanSave(completion.documentID)
    }

    private func handleReturnToReaderRequest(_ request: MarkdownEditorReturnToReaderRequest) {
        // Keep the editor open with the writer's text intact if durable draft persistence failed.
        if request.hasUnsavedChanges && !request.draftFlushed {
            return
        }

        guard isEditing,
              session.documentID == request.documentID,
              let store,
              store.currentDocumentID == request.documentID else {
            return
        }

        let sourceText = session.text
        let expectedRevision = session.comparedDiskRevision
            ?? session.baseRevision
            ?? store.currentDocumentRevision
        let expectedDocumentURL = (store.loadedDocument?.id == request.documentID)
            ? store.loadedDocument?.fileURL
            : nil
        let keepRecoverableIndicator = request.hasUnsavedChanges
            || (session.draftRecovery?.canRecover == true)

        closeEditorPreservingDraft(cancelReturnTask: false)
        readerRecoverableDraftDocumentID = keepRecoverableIndicator ? request.documentID : nil

        if store.showSourceView, store.loadedDocument?.canRenderRichMarkdown == true {
            _ = store.setShowSourceView(false)
        }

        let target = PassageParagraphJumpTarget(
            sourceText: sourceText,
            sourceUTF16Offset: request.sourceUTF16Offset
        )
        if let expectedRevision, store.currentDocumentRevision != expectedRevision {
            pendingReaderJump = PendingReaderJump(
                documentID: request.documentID,
                target: target,
                expectedRevision: expectedRevision,
                expectedDocumentURL: expectedDocumentURL
            )
        } else {
            pendingReaderJump = nil
        }
        store.passageSelection.scheduleJumpToRenderedParagraph(
            target,
            expectedRevision: expectedRevision,
            expectedDocumentURL: expectedDocumentURL
        )
    }

    private func returnToReader(sourceUTF16Offset: Int?) {
        guard !isReturningToReader else { return }

        if !isEditing {
            if openingDocumentID != nil || openTask != nil {
                closeEditorPreservingDraft(cancelReturnTask: false)
            }
            return
        }

        guard session.isOpen else {
            isEditing = false
            return
        }

        returnRequestToken &+= 1
        let myReturnToken = returnRequestToken
        isReturningToReader = true
        returningDocumentID = session.documentID
        if let libraryID = session.documentID?.libraryID {
            recentDraftQueueLibraryIDs.insert(libraryID)
        }

        returnTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.returnRequestToken == myReturnToken {
                    self.isReturningToReader = false
                    self.returningDocumentID = nil
                    self.returnTask = nil
                }
            }
            _ = await self.session.returnToReader(sourceUTF16Offset: sourceUTF16Offset)
        }
    }

    private func saveAfterConflictReview() {
        guard isEditing,
              session.isOpen,
              session.conflict != nil,
              !isSaveInFlight,
              !session.saveState.isSaving else {
            return
        }

        let myGeneration = controllerGeneration
        saveActionToken &+= 1
        let mySaveToken = saveActionToken
        isSaveInFlight = true
        savingDocumentID = session.documentID
        if let libraryID = session.documentID?.libraryID {
            recentDraftQueueLibraryIDs.insert(libraryID)
        }

        saveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.saveActionToken == mySaveToken {
                    self.isSaveInFlight = false
                    self.savingDocumentID = nil
                    self.saveTask = nil
                }
            }
            guard self.controllerGeneration == myGeneration else { return }
            _ = await self.session.saveAfterConflictReview()
        }
    }

    private func useDiskVersion() {
        guard isEditing,
              session.isOpen,
              session.conflict != nil,
              draftActionTask == nil,
              !isSaveInFlight,
              !session.saveState.isSaving else {
            return
        }

        let myGeneration = controllerGeneration
        draftActionToken &+= 1
        let myDraftToken = draftActionToken
        draftActionDocumentID = session.documentID

        draftActionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.draftActionToken == myDraftToken {
                    self.draftActionDocumentID = nil
                    self.draftActionTask = nil
                }
            }
            guard self.controllerGeneration == myGeneration else { return }
            let applied = await self.session.useDiskVersion()
            if applied, self.controllerGeneration == myGeneration {
                self.readerRecoverableDraftDocumentID = nil
                if self.unpersistedBufferDocumentID == self.session.documentID {
                    self.clearUnpersistedBufferTracking()
                }
                if let docID = self.session.documentID,
                   let library = self.store?.library(for: docID.libraryID) {
                    self.refreshActiveDocumentFilesystemIdentity(for: docID, in: library)
                }
            }
        }
    }

    private func recoverDraft() {
        guard isEditing,
              session.isOpen,
              session.hasRecoverableDraft,
              draftActionTask == nil,
              !isSaveInFlight,
              !session.saveState.isSaving else {
            return
        }

        let myGeneration = controllerGeneration
        draftActionToken &+= 1
        let myDraftToken = draftActionToken
        draftActionDocumentID = session.documentID

        draftActionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.draftActionToken == myDraftToken {
                    self.draftActionDocumentID = nil
                    self.draftActionTask = nil
                }
            }
            guard self.controllerGeneration == myGeneration else { return }
            _ = await self.session.recoverDraft()
        }
    }

    private func discardDraft() {
        guard isEditing,
              session.isOpen,
              session.hasRecoverableDraft,
              draftActionTask == nil else {
            return
        }

        let myGeneration = controllerGeneration
        draftActionToken &+= 1
        let myDraftToken = draftActionToken
        draftActionDocumentID = session.documentID

        draftActionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.draftActionToken == myDraftToken {
                    self.draftActionDocumentID = nil
                    self.draftActionTask = nil
                }
            }
            guard self.controllerGeneration == myGeneration else { return }
            let outcome = await self.session.discardDraft()
            if case .discarded = outcome, self.controllerGeneration == myGeneration {
                self.readerRecoverableDraftDocumentID = nil
            }
        }
    }

    private func dismissStatusMessage() {
        session.dismissStatusMessage()
    }

    // MARK: - Private Coordination Helpers

    private var activeUnpersistedDocumentID: DocumentID? {
        guard let retainedID = unpersistedBufferDocumentID,
              session.isOpen,
              session.documentID == retainedID,
              sessionHasCriticalUnsavedState else {
            return nil
        }
        return retainedID
    }

    private var sessionHasCriticalUnsavedState: Bool {
        session.isOpen
            && (session.hasUnsavedChanges
                || session.hasActiveConflict
                || session.needsFlushBeforeQuit)
    }

    private var isPreservingFailedOrPendingClose: Bool {
        !isEditing
            && openingDocumentID == nil
            && !isReturningToReader
            && (activeUnpersistedDocumentID != nil || (pendingCloseTask != nil && session.isOpen))
    }

    private func clearUnpersistedBufferTracking() {
        unpersistedBufferDocumentID = nil
        unpersistedBufferErrorMessage = nil
    }

    private func failureDetail(for documentID: DocumentID) -> String {
        session.lastDraftPersistenceError
            ?? session.statusMessage
            ?? "Could not save recovery draft for “\(documentID.fileName)”."
    }

    private func restoreUnpersistedEditor(
        for documentID: DocumentID,
        in store: AppStore,
        notifyBanner: Bool
    ) {
        guard session.isOpen, session.documentID == documentID else { return }
        let liveLibrary = store.library(for: documentID.libraryID)
        activeLibraryRootPath = liveLibrary?.rootPath
        if let liveLibrary {
            refreshActiveDocumentFilesystemIdentity(for: documentID, in: liveLibrary)
        } else {
            activeDocumentFilesystemIdentity = nil
        }
        suppressedFallbackRename = nil
        readerRecoverableDraftDocumentID = nil
        isEditing = true
        if notifyBanner {
            let detail = unpersistedBufferErrorMessage ?? failureDetail(for: documentID)
            store.showBanner(
                "Restored unsaved edits for “\(documentID.fileName)”. \(detail)",
                kind: .warning
            )
        }
    }

    private func closeEditorPreservingDraft(
        cancelReturnTask: Bool,
        onClosedBanner: String? = nil
    ) {
        let closingDocID = session.documentID ?? openingDocumentID
        let shouldCloseSession = session.isOpen || openingDocumentID != nil || pendingCloseTask != nil

        controllerGeneration &+= 1
        isEditing = false
        openingDocumentID = nil
        pendingRenameTargetID = nil
        activeLibraryRootPath = nil
        activeDocumentFilesystemIdentity = nil
        suppressedFallbackRename = nil

        openTask?.cancel()
        refreshTask?.cancel()
        refreshTask = nil
        renameTaskToken &+= 1
        renameTask?.cancel()
        renameTask = nil
        identityRefreshToken &+= 1
        identityRefreshTask?.cancel()
        identityRefreshTask = nil
        draftActionToken &+= 1
        draftActionTask?.cancel()
        draftActionTask = nil
        draftActionDocumentID = nil

        if cancelReturnTask {
            returnRequestToken &+= 1
            returnTask?.cancel()
            returnTask = nil
            returningDocumentID = nil
            isReturningToReader = false
        }

        guard shouldCloseSession else {
            if let onClosedBanner {
                store?.showBanner(onClosedBanner, kind: .warning)
            }
            return
        }

        if let closingDocID {
            recentDraftQueueLibraryIDs.insert(closingDocID.libraryID)
        }

        let previousClose = pendingCloseTask
        let session = self.session
        pendingCloseToken &+= 1
        let myToken = pendingCloseToken
        pendingCloseCount += 1
        if let closingDocID {
            pendingCloseDocuments[myToken] = closingDocID
        }

        pendingCloseTask = Task<Bool, Never> { @MainActor [weak self] in
            let priorOK = await previousClose?.value ?? true
            let closedOK = await session.close()
            if let self {
                self.pendingCloseCount = max(0, self.pendingCloseCount - 1)
                self.pendingCloseDocuments.removeValue(forKey: myToken)
                let isLatestClose = (self.pendingCloseToken == myToken)
                if isLatestClose {
                    self.pendingCloseTask = nil
                }
                self.handleCloseCompletion(
                    closedOK: closedOK,
                    closingDocumentID: closingDocID,
                    isLatestClose: isLatestClose,
                    onClosedBanner: onClosedBanner
                )
            }
            return priorOK && closedOK
        }
    }

    private func handleCloseCompletion(
        closedOK: Bool,
        closingDocumentID: DocumentID?,
        isLatestClose: Bool,
        onClosedBanner: String?
    ) {
        guard isLatestClose else { return }

        if closedOK {
            if !session.isOpen {
                clearUnpersistedBufferTracking()
            }
            if let onClosedBanner {
                store?.showBanner(onClosedBanner, kind: .warning)
            }
            return
        }

        if session.isOpen,
           let retainedID = session.documentID,
           sessionHasCriticalUnsavedState {
            let detail = failureDetail(for: retainedID)
            unpersistedBufferDocumentID = retainedID
            unpersistedBufferErrorMessage = detail

            guard let store else { return }

            if store.currentDocumentID == retainedID {
                restoreUnpersistedEditor(for: retainedID, in: store, notifyBanner: false)
                store.showBanner(
                    "Kept editor open for “\(retainedID.fileName)” because its recovery draft could not be saved: \(detail)",
                    kind: .warning
                )
            } else {
                store.showBanner(
                    "Could not save recovery draft for “\(retainedID.fileName)”: \(detail) Your edits are still kept in memory — return to “\(retainedID.fileName)” to recover or save them.",
                    kind: .warning
                )
            }
            return
        }

        clearUnpersistedBufferTracking()
        let fallbackName = closingDocumentID?.fileName ?? "document"
        let detail = session.lastDraftPersistenceError
            ?? session.statusMessage
            ?? "Could not finish draft cleanup for “\(fallbackName)”."
        store?.showBanner(detail, kind: .warning)
    }

    private func scheduleExternalRefresh(for documentID: DocumentID, currentRevision: String?) {
        let myGeneration = controllerGeneration
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            guard let self,
                  !Task.isCancelled,
                  self.controllerGeneration == myGeneration,
                  self.isEditing,
                  self.session.documentID == documentID else {
                return
            }
            let outcome = await self.session.handleExternalChange(
                for: documentID,
                currentRevision: currentRevision
            )
            guard !Task.isCancelled,
                  self.controllerGeneration == myGeneration,
                  self.session.documentID == documentID else {
                return
            }
            switch outcome {
            case .reloaded, .conflictDetected:
                if let library = self.store?.library(for: documentID.libraryID) {
                    self.refreshActiveDocumentFilesystemIdentity(for: documentID, in: library)
                }
            case .unchanged, .fileMissing, .failed, .ignored:
                break
            }
        }
    }

    private func scheduleOfflineFlushAndRefresh(for documentID: DocumentID) {
        let myGeneration = controllerGeneration
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            guard let self,
                  !Task.isCancelled,
                  self.controllerGeneration == myGeneration,
                  self.isEditing,
                  self.session.documentID == documentID else {
                return
            }
            _ = await self.session.flushDraft()
            guard !Task.isCancelled,
                  self.controllerGeneration == myGeneration,
                  self.isEditing,
                  self.session.documentID == documentID else {
                return
            }
            _ = await self.session.handleExternalChange(
                for: documentID,
                currentRevision: nil
            )
        }
    }

    /// Applies one complete batch of external renames for `libraryID` exactly once:
    /// routes through `MarkdownEditorSession.handleExternalRenames` (with flush and serialization)
    /// when `libraryID` has an open session or pending editor work, or directly through
    /// `EditorDraftStore.applyRenames` for passive non-editor moves without decoding all drafts.
    @discardableResult
    func reconcileExternalRenames(
        _ renames: [DocumentID: DocumentID],
        forLibraryID libraryID: UUID
    ) async -> Bool {
        guard !renames.isEmpty else { return false }

        let representativeDocID: DocumentID
        if let sessionDocID = session.documentID, sessionDocID.libraryID == libraryID {
            representativeDocID = sessionDocID
        } else if let openingID = openingDocumentID, openingID.libraryID == libraryID {
            representativeDocID = openingID
        } else if let firstTarget = renames.values.first(where: { $0.libraryID == libraryID }) {
            representativeDocID = firstTarget
        } else if let firstSource = renames.keys.first(where: { $0.libraryID == libraryID }) {
            representativeDocID = firstSource
        } else {
            return false
        }

        let trackedPendingTarget: DocumentID?
        if isEditing,
           let sessionDocID = session.documentID,
           sessionDocID.libraryID == libraryID,
           let renamedTarget = renames[sessionDocID],
           renamedTarget != sessionDocID {
            pendingRenameTargetID = renamedTarget
            trackedPendingTarget = renamedTarget
            refreshTask?.cancel()
            refreshTask = nil
        } else {
            trackedPendingTarget = nil
        }

        let previousTask = externalRenameTask
        externalRenameTaskToken &+= 1
        let myToken = externalRenameTaskToken
        activeExternalRenameCount += 1
        activeExternalRenameDocuments[myToken] = representativeDocID

        let task = Task<Bool, Never> { @MainActor [weak self] in
            if let previousTask {
                _ = await previousTask.value
            }
            guard let self else { return false }
            defer {
                self.activeExternalRenameCount = max(0, self.activeExternalRenameCount - 1)
                self.activeExternalRenameDocuments.removeValue(forKey: myToken)
                if self.externalRenameTaskToken == myToken {
                    self.externalRenameTask = nil
                }
                if let trackedPendingTarget, self.pendingRenameTargetID == trackedPendingTarget {
                    self.pendingRenameTargetID = nil
                }
            }
            return await self.performReconcileExternalRenames(
                renames,
                forLibraryID: libraryID
            )
        }

        externalRenameTask = task
        return await task.value
    }

    private func performReconcileExternalRenames(
        _ renames: [DocumentID: DocumentID],
        forLibraryID libraryID: UUID
    ) async -> Bool {
        await settleInFlightEditorTasksForRename(in: libraryID)

        guard let store, store.library(for: libraryID) != nil else {
            return false
        }

        if !session.needsFlushBeforeQuit {
            if let openLibraryID = session.documentID?.libraryID {
                recentDraftQueueLibraryIDs = [openLibraryID]
            } else {
                recentDraftQueueLibraryIDs.removeAll()
            }
        }

        let sessionOwnsLibrary = session.isOpen && session.documentID?.libraryID == libraryID
        let sessionHasPendingQueueForLibrary = session.needsFlushBeforeQuit
            && recentDraftQueueLibraryIDs.contains(libraryID)

        if sessionOwnsLibrary || sessionHasPendingQueueForLibrary {
            return await applyBatchRenamesThroughSession(
                renames,
                forLibraryID: libraryID,
                in: store
            )
        }

        return await applyPassiveBatchRenames(renames, in: store)
    }

    private func settleInFlightEditorTasksForRename(in libraryID: UUID) async {
        for _ in 0..<8 {
            var awaitedAny = false

            if openingDocumentID?.libraryID == libraryID || activeOpenLibraryID == libraryID,
               let task = openTask {
                awaitedAny = true
                await task.value
            }
            if returningDocumentID?.libraryID == libraryID,
               let task = returnTask {
                awaitedAny = true
                await task.value
            }
            if draftActionDocumentID?.libraryID == libraryID,
               let task = draftActionTask {
                awaitedAny = true
                await task.value
            }
            if savingDocumentID?.libraryID == libraryID,
               let task = saveTask {
                awaitedAny = true
                await task.value
            }
            if pendingRenameTargetID?.libraryID == libraryID
                || session.documentID?.libraryID == libraryID,
               let task = renameTask {
                awaitedAny = true
                await task.value
            }
            if let closeTask = pendingCloseTask,
               pendingCloseDocuments.values.contains(where: { $0.libraryID == libraryID }) {
                awaitedAny = true
                _ = await closeTask.value
            }

            if !awaitedAny {
                break
            }
        }
    }

    private func applyBatchRenamesThroughSession(
        _ renames: [DocumentID: DocumentID],
        forLibraryID libraryID: UUID,
        in store: AppStore
    ) async -> Bool {
        let sessionOldID = session.documentID
        let expectedSessionNewID = sessionOldID.flatMap { oldID in
            renames[oldID].flatMap { $0 != oldID ? $0 : nil }
        }
        let retainedOldUnpersistedID = unpersistedBufferDocumentID

        if isEditing, let expectedSessionNewID {
            pendingRenameTargetID = expectedSessionNewID
        }
        refreshTask?.cancel()
        refreshTask = nil

        defer {
            if let expectedSessionNewID, pendingRenameTargetID == expectedSessionNewID {
                pendingRenameTargetID = nil
            }
        }

        let succeeded = await session.handleExternalRenames(renames)

        let sessionNewID = session.documentID
        let didRelocateActiveSession = (sessionOldID != nil && sessionNewID != sessionOldID)

        if let oldID = sessionOldID,
           let newID = sessionNewID,
           newID != oldID {
            if retainedOldUnpersistedID == oldID && unpersistedBufferDocumentID == oldID {
                unpersistedBufferDocumentID = newID
                if !succeeded {
                    unpersistedBufferErrorMessage = failureDetail(for: newID)
                }
            }
            if let liveLibrary = store.library(for: libraryID) {
                refreshActiveDocumentFilesystemIdentity(for: newID, in: liveLibrary)
            }
            suppressedFallbackRename = nil
        } else if !succeeded,
                  let oldID = sessionOldID,
                  let expectedSessionNewID,
                  session.documentID == oldID {
            suppressedFallbackRename = SuppressedFallbackRename(from: oldID, to: expectedSessionNewID)
        }

        updateReaderRecoverableDraftIndicator(after: renames, outcomes: nil, in: store)

        if !succeeded {
            let detail = session.lastDraftPersistenceError
                ?? session.statusMessage
                ?? "Could not relocate editor drafts after rename."
            store.showBanner(detail, kind: .warning)
            return didRelocateActiveSession
        }

        return true
    }

    private func applyPassiveBatchRenames(
        _ renames: [DocumentID: DocumentID],
        in store: AppStore
    ) async -> Bool {
        do {
            let outcomes = try await store.editorDraftStore.applyRenames(renames)
            updateReaderRecoverableDraftIndicator(after: renames, outcomes: outcomes, in: store)
            return outcomes.values.contains { outcome in
                if case .relocated = outcome {
                    return true
                }
                return false
            }
        } catch {
            CrashReporting.record(error, operation: "editor_draft_store.reconcile")
            store.showBanner(
                "Could not relocate editor drafts after rename: \(error.localizedDescription)",
                kind: .warning
            )
            return false
        }
    }

    private func updateReaderRecoverableDraftIndicator(
        after renames: [DocumentID: DocumentID],
        outcomes: [DocumentID: EditorDraftRelocateOutcome]?,
        in store: AppStore
    ) {
        guard let currentIndicator = readerRecoverableDraftDocumentID else { return }
        if let newID = renames[currentIndicator] {
            if let outcomes {
                if case .relocated = outcomes[currentIndicator],
                   store.currentDocumentID == newID {
                    readerRecoverableDraftDocumentID = newID
                } else {
                    readerRecoverableDraftDocumentID = nil
                }
            } else if store.currentDocumentID == newID {
                readerRecoverableDraftDocumentID = newID
            } else {
                readerRecoverableDraftDocumentID = nil
            }
        } else if store.currentDocumentID != currentIndicator {
            readerRecoverableDraftDocumentID = nil
        }
    }

    private func refreshActiveDocumentFilesystemIdentity(
        for documentID: DocumentID,
        in library: LibraryRecord
    ) {
        activeDocumentFilesystemIdentity = nil
        identityRefreshToken &+= 1
        let myToken = identityRefreshToken
        let myGeneration = controllerGeneration
        identityRefreshTask?.cancel()
        identityRefreshTask = Task { @MainActor [weak self] in
            let identity = await Task.detached(priority: .utility) {
                guard let url = LibraryFileSystem.resolveDocumentURL(for: documentID, in: library) else {
                    return nil as FilesystemIdentity?
                }
                return LibraryFileSystem.fileIdentity(of: url)
            }.value
            guard let self,
                  !Task.isCancelled,
                  self.identityRefreshToken == myToken,
                  self.controllerGeneration == myGeneration,
                  self.session.documentID == documentID else {
                return
            }
            self.activeDocumentFilesystemIdentity = identity
        }
    }

    private func scheduleVerifiedExternalRenameIfMoved(
        from oldDocumentID: DocumentID,
        to newDocumentID: DocumentID,
        in library: LibraryRecord
    ) {
        let isExcludedDestination = LibraryFileSystem.isPathExcluded(
            relativePath: newDocumentID.relativePath,
            exclusions: library.exclusions,
            isDirectory: false
        )
        let isValidDestinationPath: Bool
        if case .success = MarkdownEditorDiskIO.validateRelativeMarkdownPath(newDocumentID.relativePath) {
            isValidDestinationPath = true
        } else {
            isValidDestinationPath = false
        }

        guard !isExcludedDestination, isValidDestinationPath else {
            closeEditorPreservingDraft(cancelReturnTask: true)
            return
        }

        let myGeneration = controllerGeneration
        let recordedIdentity = activeDocumentFilesystemIdentity
        renameTaskToken &+= 1
        let myRenameToken = renameTaskToken
        pendingRenameTargetID = newDocumentID
        renameTask?.cancel()
        refreshTask?.cancel()
        refreshTask = nil

        renameTask = Task { @MainActor [weak self] in
            defer {
                if let self {
                    if self.renameTaskToken == myRenameToken {
                        self.renameTask = nil
                    }
                    if self.pendingRenameTargetID == newDocumentID {
                        self.pendingRenameTargetID = nil
                    }
                }
            }

            let verifiedMove = await Task.detached(priority: .utility) {
                let oldURL = LibraryFileSystem.resolveDocumentURL(for: oldDocumentID, in: library)
                let newURL = LibraryFileSystem.resolveDocumentURL(for: newDocumentID, in: library)
                guard let newURL,
                      let newIdentity = LibraryFileSystem.fileIdentity(of: newURL) else {
                    return (isRename: false, newIdentity: nil as FilesystemIdentity?)
                }
                if let recordedIdentity {
                    return (isRename: newIdentity == recordedIdentity, newIdentity: newIdentity)
                }
                let oldIdentity = oldURL.flatMap { LibraryFileSystem.fileIdentity(of: $0) }
                return (isRename: oldIdentity == nil, newIdentity: newIdentity)
            }.value

            guard let self,
                  !Task.isCancelled,
                  self.controllerGeneration == myGeneration,
                  self.isEditing,
                  self.session.documentID == oldDocumentID,
                  self.store?.currentDocumentID == newDocumentID else {
                return
            }

            guard verifiedMove.isRename else {
                // Normal navigation or unrelated selection must never be treated as a filesystem rename.
                self.closeEditorPreservingDraft(cancelReturnTask: true)
                return
            }

            let relocated = await self.session.handleExternalRenames([oldDocumentID: newDocumentID])
            guard !Task.isCancelled,
                  self.controllerGeneration == myGeneration else {
                return
            }
            if let movedIdentity = verifiedMove.newIdentity,
               self.session.documentID == newDocumentID {
                self.activeDocumentFilesystemIdentity = movedIdentity
            }
            guard relocated,
                  self.isEditing,
                  self.session.documentID == newDocumentID else {
                return
            }

            _ = await self.session.handleExternalChange(
                for: newDocumentID,
                currentRevision: nil
            )
        }
    }

    func waitForDraftProbeForTesting() async {
        while let task = draftProbeTask {
            let token = draftProbeGeneration
            await task.value
            if draftProbeGeneration == token {
                break
            }
        }
    }

    private func probeRecoverableDraftForReader(document: LoadedDocument) {
        guard let store,
              eligibleEditingTarget(in: store)?.document.id == document.id else {
            draftProbeGeneration &+= 1
            draftProbeTask?.cancel()
            draftProbeTask = nil
            readerRecoverableDraftDocumentID = nil
            return
        }

        draftProbeGeneration &+= 1
        let probeToken = draftProbeGeneration
        let targetDocID = document.id
        let fileURL = document.fileURL
        let currentRevision = document.contentRevision
        let draftStore = store.editorDraftStore

        draftProbeTask?.cancel()
        draftProbeTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.draftProbeGeneration == probeToken {
                    self.draftProbeTask = nil
                }
            }

            if let self, let pendingClose = self.pendingCloseTask {
                _ = await pendingClose.value
            }

            guard !Task.isCancelled else { return }
            if let self {
                guard self.draftProbeGeneration == probeToken,
                      !self.isEditing,
                      self.store?.currentDocumentID == targetDocID else {
                    return
                }
            } else {
                return
            }

            let identity = await Task.detached(priority: .utility) {
                LibraryFileSystem.fileIdentity(of: fileURL)
            }.value

            guard !Task.isCancelled else { return }

            let outcome = await draftStore.restoreOutcome(
                for: targetDocID,
                currentDiskRevision: currentRevision,
                currentFilesystemIdentity: identity
            )

            guard let self,
                  !Task.isCancelled,
                  self.draftProbeGeneration == probeToken,
                  !self.isEditing,
                  let liveStore = self.store,
                  liveStore.currentDocumentID == targetDocID,
                  self.eligibleEditingTarget(in: liveStore)?.document.id == targetDocID else {
                return
            }

            switch outcome {
            case .found(let draft, _):
                if draft.documentID == targetDocID {
                    self.readerRecoverableDraftDocumentID = targetDocID
                } else if self.readerRecoverableDraftDocumentID == targetDocID {
                    self.readerRecoverableDraftDocumentID = nil
                }
            case .foundRenamed(let draft, _, _):
                if draft.documentID.libraryID == targetDocID.libraryID {
                    self.readerRecoverableDraftDocumentID = targetDocID
                } else if self.readerRecoverableDraftDocumentID == targetDocID {
                    self.readerRecoverableDraftDocumentID = nil
                }
            case .none, .invalidRecord:
                // Fail closed in reader mode: storage errors and unreadable/corrupt records must
                // not advertise a recoverable draft. Genuinely corrupt individual records remain
                // visible and discardable when opening the document in the editor.
                if self.readerRecoverableDraftDocumentID == targetDocID {
                    self.readerRecoverableDraftDocumentID = nil
                }
            }
        }
    }

    private func eligibleEditingTarget(
        in store: AppStore
    ) -> (document: LoadedDocument, library: LibraryRecord)? {
        guard let currentDocID = store.currentDocumentID,
              let loaded = store.loadedDocument,
              loaded.id == currentDocID,
              let library = store.library(for: currentDocID.libraryID),
              !store.offlineLibraryIDs.contains(library.id) else {
            return nil
        }

        guard loaded.format == .markdown,
              !loaded.isTruncatedExcerpt,
              loaded.fallbackReason == nil,
              loaded.fileSizeBytes <= Int64(MarkdownEditorSession.defaultMaxEditableBytes) else {
            return nil
        }

        guard case .success = MarkdownEditorDiskIO.validateRelativeMarkdownPath(currentDocID.relativePath) else {
            return nil
        }

        guard !LibraryFileSystem.isPathExcluded(
            relativePath: currentDocID.relativePath,
            exclusions: library.exclusions,
            isDirectory: false
        ) else {
            return nil
        }

        return (loaded, library)
    }
}
