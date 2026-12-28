import AppKit
import Foundation
import NeonInkCore
import NeonInkKit
import NeonInkRendering
import Observation

enum MarkdownWorkspaceMode: String, Hashable {
    case read, live, source
}

/// Thin `@MainActor @Observable` coordinator connecting `MarkdownEditorSession`
/// to `AppStore` lifecycle events, `PassageSelectionController`, and `EditorPane`.
@MainActor
@Observable
public final class AppEditorController {
    var newNoteFocus: DocumentID?
    let attachmentReceipts = AttachmentReceipts()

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
                return "Neon Ink is still saving a recovery copy of “\(fileName)”. Wait for it to finish, then try removing “\(libraryName)” again."
            case .unpersistedClosedBuffer:
                return "Could not remove “\(libraryName)” because unsaved edits for “\(fileName)” could not be saved as a recovery copy and are only held in memory. Reopen “\(fileName)” to save or copy them first."
            case .editorOperationInFlight:
                return "Could not remove “\(libraryName)” while an editor action for “\(fileName)” is still in progress. Try again once it finishes."
            }
        }
    }

    // MARK: - Observable State

    /// Whether the Markdown source editor is actively presented for the current document.
    public private(set) var isEditing: Bool = false {
        didSet {
            guard oldValue != isEditing, let store, let document = store.loadedDocument else { return }
            if isEditing, document.id == session.documentID {
                store.folds.refresh(document, editor: session)
            } else if !isEditing, store.folds.isUsingEditor {
                // Closing the session may finish later or fail to flush its draft.
                store.folds.refresh(document)
            }
        }
    }

    /// An open is in flight and the reader is still showing in its place.
    var isOpening: Bool { openingDocumentID != nil }

    var recoveryMode: MarkdownWorkspaceMode?
    private var editorMode: MarkdownWorkspaceMode = .live

    /// A conflict can temporarily force Source without changing the chosen mode.
    var resumeMode: MarkdownWorkspaceMode {
        if isEditing || openingDocumentID != nil { return editorMode }
        return hasRecoverableDraft ? recoveryMode ?? .read : .read
    }

    var mode: MarkdownWorkspaceMode {
        guard isEditing else { return .read }
        return session.hasActiveConflict ? .source : editorMode
    }

    var livePreviewDocument: LivePreviewDocument? {
        guard mode == .live, let store, let document = store.loadedDocument,
              document.id == session.documentID, let library = store.library(for: document.id.libraryID) else { return nil }
        return LivePreviewDocument(fileURL: document.fileURL, libraryRoot: library.rootURL, wiki: WikiLibrary(library: library, source: document.id))
    }

    /// Source and Live share the same editor, session and undo stack. Only Read
    /// needs the existing draft flush and saved-document navigation path.
    func selectMode(_ requested: MarkdownWorkspaceMode) {
        guard requested != mode else { return }
        if requested == .read {
            if paneState?.canReturnToReader != false { returnToReader() }
        } else if !session.hasActiveConflict || !isEditing {
            if !isEditing { beginEditing() }
            editorMode = requested
        }
    }

    /// Opens Read at the text on screen, which can be far from the insertion point.
    func readCurrentParagraph() {
        guard isEditing, paneState?.canReturnToReader != false else { return }
        returnToReader(sourceUTF16Offset: readingPosition.offsetIfCaretIsOffscreen())
    }

    public struct FindRequest: Equatable {
        let id = UUID()
        let action: NSFindPanelAction
    }

    private(set) var findRequest: FindRequest?

    func find(_ action: NSFindPanelAction) {
        guard isEditing, !session.hasActiveConflict else { return }
        findRequest = FindRequest(action: action)
    }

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
            || isDraftActionInFlight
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
        return readerDraft?.id == currentDocID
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
            store?.passageResearch?.draftChanged(to: session.text)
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
                self?.startSave(isConflictReview: true)
            },
            onUseDiskVersion: { [weak self] in
                self?.useDiskVersion()
            },
            onDismissStatusMessage: { [weak self] in
                self?.session.dismissStatusMessage()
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

    private struct TrackedTask<Success: Sendable>: Sendable {
        private(set) var token: UInt64 = 0
        private(set) var task: Task<Success, Never>?
        private(set) var documentID: DocumentID?
        private(set) var libraryID: UUID?

        var isRunning: Bool {
            task != nil
        }

        func targets(libraryID: UUID) -> Bool {
            guard task != nil else { return false }
            return self.libraryID == libraryID || documentID?.libraryID == libraryID
        }

        @discardableResult
        mutating func advanceToken(
            documentID: DocumentID? = nil,
            libraryID: UUID? = nil,
            cancelExisting: Bool = false
        ) -> UInt64 {
            if cancelExisting {
                task?.cancel()
                task = nil
            }
            token &+= 1
            self.documentID = documentID
            self.libraryID = libraryID ?? documentID?.libraryID
            return token
        }

        mutating func store(_ task: Task<Success, Never>, token: UInt64) {
            guard self.token == token else { return }
            self.task = task
        }

        @discardableResult
        mutating func finish(token: UInt64) -> Bool {
            guard self.token == token else { return false }
            task = nil
            documentID = nil
            libraryID = nil
            return true
        }

        mutating func cancel() {
            token &+= 1
            task?.cancel()
            task = nil
            documentID = nil
            libraryID = nil
        }
    }

    private enum VoidTaskSlot: Sendable {
        case open
        case save
        case returnToReader
        case draftAction
        case refresh
        case rename
        case draftProbe
        case identityRefresh
    }

    private var readerDraft: (id: DocumentID, revision: String)?

    var draftAndDiskDiverged: Bool {
        guard hasRecoverableDraft, let current = store?.loadedDocument else { return false }
        if session.isOpen, session.documentID == current.id {
            if session.hasActiveConflict { return true }
            if let base = session.recoverableDraftBaseRevision { return base != current.contentRevision }
        }
        return readerDraft?.id == current.id && readerDraft?.revision != current.contentRevision
    }

    private var pendingCloseCount: Int = 0
    private var activeExternalRenameCount: Int = 0
    private var isReturningToReader: Bool = false
    private var isSaveInFlight: Bool = false
    private var isDraftActionInFlight: Bool = false

    @ObservationIgnored private(set) weak var store: AppStore?
    @ObservationIgnored let session: MarkdownEditorSession
    @ObservationIgnored let readingPosition: EditorReadingPosition

    @ObservationIgnored private var controllerGeneration: UInt64 = 0
    private var openingDocumentID: DocumentID?
    @ObservationIgnored private var pendingRenameTargetID: DocumentID?
    @ObservationIgnored private var pendingReaderJump: PendingReaderJump?
    @ObservationIgnored private var savedComparisonJump: PendingReaderJump?
    @ObservationIgnored private var activeLibraryRootPath: String?
    @ObservationIgnored private var activeDocumentFilesystemIdentity: FilesystemIdentity?
    @ObservationIgnored private var suppressedFallbackRename: SuppressedFallbackRename?
    @ObservationIgnored private var pendingCloseDocuments: [UInt64: DocumentID] = [:]
    @ObservationIgnored private var activeExternalRenameDocuments: [UInt64: DocumentID] = [:]
    @ObservationIgnored private var recentDraftQueueLibraryIDs: Set<UUID> = []

    @ObservationIgnored private var openTask = TrackedTask<Void>()
    @ObservationIgnored private var refreshTask = TrackedTask<Void>()
    @ObservationIgnored private var renameTask = TrackedTask<Void>()
    @ObservationIgnored private var externalRenameTask = TrackedTask<Bool>()
    @ObservationIgnored private var returnTask = TrackedTask<Void>()
    @ObservationIgnored private var saveTask = TrackedTask<Void>()
    @ObservationIgnored var beforeSaveWaitForTesting: (@MainActor (DocumentID?) -> Void)?
    @ObservationIgnored private var draftActionTask = TrackedTask<Void>()
    @ObservationIgnored private var draftProbeTask = TrackedTask<Void>()
    @ObservationIgnored private var identityRefreshTask = TrackedTask<Void>()
    @ObservationIgnored private var pendingCloseTask = TrackedTask<Bool>()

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
        self.readingPosition = EditorReadingPosition(store: store)
        self.session = session
        configureSessionCallbacks()
    }

    isolated deinit {
        openTask.cancel()
        refreshTask.cancel()
        renameTask.cancel()
        returnTask.cancel()
        draftProbeTask.cancel()
        identityRefreshTask.cancel()
    }

    // MARK: - AppStore Lifecycle Hooks

    /// Newer navigation replaces the paragraph Read was about to open at.
    func cancelReaderJump() {
        pendingReaderJump = nil
        store?.passageSelection.cancelPendingParagraphJump()
    }

    /// Called synchronously when `AppStore` is about to switch away from or clear the active document.
    /// Flushes any dirty draft durably and exits editing without losing edits.
    public func documentWillChange() {
        readingPosition.flush()
        readingPosition.cancelParkedPosition()
        recoveryMode = nil
        readingPosition.attach(nil)
        draftProbeTask.cancel()
        readerDraft = nil
        cancelReaderJump()

        if isPreservingFailedOrPendingClose {
            return
        }

        if isEditing || session.isOpen || openingDocumentID != nil || isReturningToReader {
            closeEditorPreservingDraft(cancelReturnTask: true)
        } else {
            controllerGeneration &+= 1
            refreshTask.cancel()
            renameTask.cancel()
            pendingRenameTargetID = nil
            suppressedFallbackRename = nil
            activeDocumentFilesystemIdentity = nil
            identityRefreshTask.cancel()
        }
    }

    /// Called synchronously when `AppStore` loads a document or refreshes the currently open document.
    /// Preserves the active editor when the same document reloads and probes pending recoverable drafts in reader mode.
    public func documentDidLoad() {
        guard let store else { return }

        if let currentDocID = store.currentDocumentID,
           !isEditing,
           !pendingCloseTask.isRunning,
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
            draftProbeTask.cancel()
            readerDraft = nil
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
                if readerDraft?.id.libraryID == libraryID {
                    readerDraft = nil
                }
                if !retainingUnpersisted {
                    closeEditorPreservingDraft(cancelReturnTask: true)
                }
                return
            }

            if store.offlineLibraryIDs.contains(libraryID) {
                if readerDraft?.id.libraryID == libraryID {
                    readerDraft = nil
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
                if readerDraft?.id == activeEditingID {
                    readerDraft = nil
                }
                if !retainingUnpersisted {
                    let closedBanner = hadUnsaved
                        ? "Closed editor because “\(activeEditingID.relativePath)” is now excluded by library settings. We kept your unsaved changes."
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
                draftProbeTask.cancel()
                readerDraft = nil
            }
        } else if readerDraft?.id.libraryID == libraryID {
            readerDraft = nil
        }
    }

    // MARK: - Removal & Unpersisted Buffer Safety

    /// Returns a non-nil blocker when removing `libraryID` would silently drop active, saving,
    /// pending-close, or unpersisted editor work, or race an in-flight editor write.
    public func libraryRemovalBlocker(for libraryID: UUID) -> LibraryRemovalBlocker? {
        fileOperationBlocker(for: libraryID, naming: nil)
    }

    func fileOperationBlocker(for libraryID: UUID, naming: DocumentID?) -> LibraryRemovalBlocker? {
        // A new note may already have body text while its own rename runs.
        let namingCurrent = naming != nil && session.documentID == naming && session.pendingFileMove != nil
            && session.isEditable && !session.hasActiveConflict
        if isSaveInFlight || session.saveState.isSaving {
            if let docID = saveTask.documentID ?? session.documentID, docID.libraryID == libraryID {
                return .saveInFlight(docID)
            }
        }

        if let pendingCloseDoc = pendingCloseDocuments.values.first(where: { $0.libraryID == libraryID }) {
            return .pendingClose(pendingCloseDoc)
        }

        if let retainedID = activeUnpersistedDocumentID, retainedID.libraryID == libraryID {
            return .unpersistedClosedBuffer(retainedID)
        }

        if !namingCurrent, session.isOpen,
           let sessionDocID = session.documentID,
           sessionDocID.libraryID == libraryID,
           sessionHasCriticalUnsavedState {
            return .activeUnsavedEdits(sessionDocID)
        }

        if isReturningToReader,
           let docID = returnTask.documentID ?? session.documentID,
           docID.libraryID == libraryID {
            return .editorOperationInFlight(docID)
        }

        if let activeExternalRenameDoc = activeExternalRenameDocuments.values.first(where: { $0.libraryID == libraryID }) {
            return .editorOperationInFlight(activeExternalRenameDoc)
        }

        if renameTask.isRunning,
           let docID = pendingRenameTargetID ?? renameTask.documentID ?? session.documentID,
           docID.libraryID == libraryID {
            return .editorOperationInFlight(docID)
        }

        if draftActionTask.isRunning,
           let docID = draftActionTask.documentID ?? session.documentID,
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
        _ = await settleTasks(
            forLibraryID: libraryID,
            includeRefresh: true,
            includeExternalRename: true
        )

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
    public func beginEditing(recoverForComparison: Bool = false) {
        guard let store else { return }

        if let currentDocID = store.currentDocumentID,
           activeUnpersistedDocumentID == currentDocID,
           !pendingCloseTask.isRunning {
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
        if openingDocumentID == target.document.id, openTask.isRunning {
            return
        }

        editorMode = hasRecoverableDraft && recoveryMode == .source ? .source : .live
        recoveryMode = nil
        controllerGeneration &+= 1
        let myGeneration = controllerGeneration
        openingDocumentID = target.document.id
        pendingReaderJump = nil
        refreshTask.cancel()
        renameTask.cancel()
        pendingRenameTargetID = nil

        let priorReturn = returnTask.task
        let loadedDocument = target.document
        let library = target.library

        startTrackedTask(
            .open,
            documentID: loadedDocument.id,
            libraryID: library.id,
            cancelExisting: true
        ) { controller, _ in
            if let priorReturn {
                await priorReturn.value
            }
            var awaitedCloseResult: Bool?
            if let currentClose = controller.pendingCloseTask.task {
                awaitedCloseResult = await currentClose.value
            }

            guard !Task.isCancelled,
                  controller.controllerGeneration == myGeneration else {
                return
            }

            guard let store = controller.store,
                  store.currentDocumentID == loadedDocument.id else {
                controller.openingDocumentID = nil
                return
            }

            if controller.session.isOpen,
               controller.session.documentID == loadedDocument.id,
               controller.sessionHasCriticalUnsavedState {
                controller.openingDocumentID = nil
                controller.restoreUnpersistedEditor(
                    for: loadedDocument.id,
                    in: store,
                    notifyBanner: !controller.isEditing
                )
                controller.scheduleExternalRefresh(
                    for: loadedDocument.id,
                    currentRevision: loadedDocument.contentRevision
                )
                return
            }

            if controller.session.isOpen,
               let blockingDocID = controller.session.documentID,
               blockingDocID != loadedDocument.id,
               controller.sessionHasCriticalUnsavedState {
                let flushedNow: Bool
                if awaitedCloseResult == false {
                    flushedNow = false
                } else {
                    flushedNow = await controller.session.close()
                }
                guard !Task.isCancelled,
                      controller.controllerGeneration == myGeneration else {
                    return
                }
                if flushedNow && !controller.session.isOpen {
                    controller.clearUnpersistedBufferTracking()
                } else if controller.session.isOpen, let stillBlockingID = controller.session.documentID {
                    let detail = controller.failureDetail(for: stillBlockingID)
                    controller.unpersistedBufferDocumentID = stillBlockingID
                    controller.unpersistedBufferErrorMessage = detail
                    controller.openingDocumentID = nil
                    controller.isEditing = false
                    store.showBanner(
                        "Cannot edit “\(loadedDocument.id.fileName)” while unsaved edits in “\(stillBlockingID.fileName)” cannot be saved as a recovery copy: \(detail) Return to “\(stillBlockingID.fileName)” to save or copy your edits first.",
                        kind: .warning
                    )
                    return
                }
            }

            guard controller.eligibleEditingTarget(in: store)?.document.id == loadedDocument.id else {
                controller.openingDocumentID = nil
                return
            }

            controller.recentDraftQueueLibraryIDs.insert(loadedDocument.id.libraryID)
            let initialSelection = store.initialEditorSelection(for: loadedDocument)
            let result = await controller.session.open(
                document: loadedDocument,
                in: library,
                initialSelection: initialSelection
            )

            guard !Task.isCancelled,
                  controller.controllerGeneration == myGeneration else {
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
                  controller.controllerGeneration == myGeneration else {
                return
            }

            controller.openingDocumentID = nil

            guard let liveStore = controller.store,
                  liveStore.currentDocumentID == loadedDocument.id else {
                if case .opened = result {
                    controller.closeEditorPreservingDraft(cancelReturnTask: false)
                }
                return
            }

            switch result {
            case .opened:
                controller.clearUnpersistedBufferTracking()
                controller.activeLibraryRootPath = library.rootPath
                controller.activeDocumentFilesystemIdentity = openedIdentity
                controller.suppressedFallbackRename = nil
                controller.readerDraft = nil
                controller.isEditing = true
                if liveStore.find.isPresented { liveStore.find.close() }
                if recoverForComparison {
                    controller.recoverDraft(compareWith: loadedDocument)
                }
            case .rejected(let rejection):
                controller.activeLibraryRootPath = nil
                controller.activeDocumentFilesystemIdentity = nil
                controller.isEditing = false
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
        afterNaming { $0.startSave(isConflictReview: false) }
    }

    /// Rename reconciliation waits for tracked editor operations. Finish the
    /// title before registering a Save or Read command to avoid a circular wait.
    private func afterNaming(_ command: @escaping @MainActor (AppEditorController) -> Void) {
        guard let store, store.newNoteTitle != nil || session.pendingFileMove != nil else {
            command(self)
            return
        }
        let generation = controllerGeneration
        Task { [weak self] in
            await store.finishNewNoteTitle()
            guard let self, generation == controllerGeneration else { return }
            command(self)
        }
    }

    /// Guarantees all pending drafts, queued session closes, and in-flight saves settle cleanly.
    /// Returns `true` when every draft write persisted without error.
    @discardableResult
    public func flushPendingDraft() async -> Bool {
        readingPosition.flush()
        let allFlushed = await settleTasks(
            forLibraryID: nil,
            includeRefresh: false,
            includeExternalRename: true
        )

        let sessionOK = await session.prepareForQuit()
        if allFlushed && sessionOK && !session.isOpen {
            clearUnpersistedBufferTracking()
        }
        return allFlushed && sessionOK
    }

    // MARK: - Private Session Callbacks & Pane Actions

    private func configureSessionCallbacks() {
        session.onBufferChange = { [weak self] change in
            guard let self, isEditing, let store, let document = store.loadedDocument,
                  session.documentID == document.id else { return }
            store.folds.refresh(document, editor: session, typing: change == .edit)
        }
        session.onSaveCompleted = { [weak self] completion in
            self?.handleSaveCompleted(completion)
        }
        session.onReturnToReader = { [weak self] request in
            self?.handleReturnToReaderRequest(request)
        }
    }

    private func handleSaveCompleted(_ completion: MarkdownEditorSaveCompletion) {
        store?.passageResearch?.didSave(completion)
        if let title = store?.newNoteTitle, title.id == completion.documentID,
           title.revision == completion.writeResult.previousRevision, let identity = completion.writeResult.filesystemIdentity {
            title.identity = identity
            title.revision = completion.writeResult.revision
        }
        if !completion.hasRemainingUnsavedChanges {
            readingPosition.didSave(completion.documentID, revision: completion.writeResult.revision)
            if readerDraft?.id == completion.documentID {
                readerDraft = nil
            }
            if unpersistedBufferDocumentID == completion.documentID {
                clearUnpersistedBufferTracking()
            }
        }
        if session.documentID == completion.documentID,
           let library = store?.library(for: completion.documentID.libraryID) {
            refreshActiveDocumentFilesystemIdentity(for: completion.documentID, in: library)
        }
        // A fast second save (including Undo/Redo) replaces the first receipt
        // before the reader catches up. Don't expose a comparison against
        // bytes the new write just verified and replaced.
        if let store, store.currentDocumentID == completion.documentID,
           store.currentDocumentRevision == completion.writeResult.previousRevision,
           completion.writeResult.previousRevision != completion.writeResult.revision {
            store.currentDocumentComparison = nil
        }
        store?.reloadAfterHumanSave(
            completion.documentID,
            saved: .init(
                revision: completion.writeResult.revision,
                data: completion.savedData,
                identity: completion.writeResult.filesystemIdentity
            )
        )
    }

    private func handleReturnToReaderRequest(_ request: MarkdownEditorReturnToReaderRequest) {
        // Keep the editor open with the writer's text intact if durable draft persistence failed.
        let hasActiveDraft = request.hasUnsavedChanges || session.hasActiveConflict
        if hasActiveDraft && !request.draftFlushed {
            return
        }

        guard isEditing,
              session.documentID == request.documentID,
              let store,
              store.currentDocumentID == request.documentID else {
            return
        }

        let comparison = savedComparisonJump
        if let comparison {
            guard comparison.documentID == request.documentID,
                  comparison.expectedRevision == store.currentDocumentRevision,
                  comparison.expectedDocumentURL == store.loadedDocument?.fileURL else {
                store.showBanner("The saved file changed. Reopen the comparison to jump to this change.", kind: .warning)
                return
            }
        }
        let sourceText = session.text
        let expectedRevision = comparison?.expectedRevision ?? session.comparedDiskRevision
            ?? session.baseRevision
            ?? store.currentDocumentRevision
        let expectedDocumentURL = (store.loadedDocument?.id == request.documentID)
            ? store.loadedDocument?.fileURL
            : nil
        let draftBase = hasActiveDraft ? session.baseRevision : session.recoverableDraftBaseRevision
        readerDraft = draftBase.map { (request.documentID, $0) }
        closeEditorPreservingDraft(cancelReturnTask: false)

        if store.showSourceView, store.loadedDocument?.canRenderRichMarkdown == true {
            _ = store.setShowSourceView(false)
        }

        let dialect = store.loadedDocument?.dialect ?? MarkdownDialect()
        let passage = dialect.passage(in: sourceText, atUTF16Offset: request.sourceUTF16Offset)
        let target = comparison?.target ?? PassageParagraphJumpTarget(
            sourceText: passage.text,
            sourceUTF16Offset: passage.offset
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

    /// A comparison's offsets address the saved revision, independent of the draft cursor.
    func showSavedChange(_ loaded: LoadedDocument, offset: Int) {
        guard isEditing, session.documentID == loaded.id else { return }
        let passage = loaded.dialect.passage(in: loaded.sourceText, atUTF16Offset: offset)
        let jump = PendingReaderJump(documentID: loaded.id,
                                     target: PassageParagraphJumpTarget(sourceText: passage.text, sourceUTF16Offset: passage.offset),
                                     expectedRevision: loaded.contentRevision, expectedDocumentURL: loaded.fileURL)
        returnToReader(sourceUTF16Offset: nil, savedChange: jump)
    }

    private func returnToReader(sourceUTF16Offset: Int?, savedChange: PendingReaderJump? = nil) {
        afterNaming { $0.startReturnToReader(sourceUTF16Offset: sourceUTF16Offset, savedChange: savedChange) }
    }

    private func startReturnToReader(sourceUTF16Offset: Int?, savedChange: PendingReaderJump?) {
        guard !isReturningToReader else { return }

        if !isEditing {
            if openingDocumentID != nil || openTask.isRunning {
                closeEditorPreservingDraft(cancelReturnTask: false)
            }
            return
        }

        guard session.isOpen else {
            isEditing = false
            return
        }

        readingPosition.flush()
        savedComparisonJump = savedChange
        isReturningToReader = true
        if let libraryID = session.documentID?.libraryID {
            recentDraftQueueLibraryIDs.insert(libraryID)
        }

        startTrackedTask(
            .returnToReader,
            documentID: session.documentID,
            onFinish: { controller in
                controller.isReturningToReader = false
                controller.savedComparisonJump = nil
            }
        ) { controller, _ in
            _ = await controller.session.returnToReader(sourceUTF16Offset: sourceUTF16Offset)
        }
    }

    private func startSave(isConflictReview: Bool) {
        guard isEditing,
              session.isOpen,
              isConflictReview ? (session.conflict != nil) : (session.conflict == nil),
              !isSaveInFlight,
              !session.saveState.isSaving else {
            return
        }

        let myGeneration = controllerGeneration
        isSaveInFlight = true
        if let libraryID = session.documentID?.libraryID {
            recentDraftQueueLibraryIDs.insert(libraryID)
        }

        startTrackedTask(
            .save,
            documentID: session.documentID,
            onFinish: { controller in
                controller.isSaveInFlight = false
            }
        ) { controller, _ in
            guard controller.controllerGeneration == myGeneration else { return }
            if isConflictReview {
                _ = await controller.session.saveAfterConflictReview()
            } else {
                _ = await controller.session.save()
            }
        }
    }

    private func startDraftAction(
        requiresIdleSave: Bool,
        action: @escaping @MainActor (AppEditorController, UInt64) async -> Void
    ) {
        guard isEditing,
              session.isOpen,
              !draftActionTask.isRunning,
              !requiresIdleSave || (!isSaveInFlight && !session.saveState.isSaving) else {
            return
        }

        let myGeneration = controllerGeneration
        isDraftActionInFlight = true
        if let libraryID = session.documentID?.libraryID {
            recentDraftQueueLibraryIDs.insert(libraryID)
        }

        startTrackedTask(
            .draftAction,
            documentID: session.documentID,
            onFinish: { controller in
                controller.isDraftActionInFlight = false
            }
        ) { controller, _ in
            guard controller.controllerGeneration == myGeneration else { return }
            await action(controller, myGeneration)
        }
    }

    private func useDiskVersion() {
        guard session.conflict != nil else { return }
        startDraftAction(requiresIdleSave: true) { controller, myGeneration in
            let applied = await controller.session.useDiskVersion()
            if applied, controller.controllerGeneration == myGeneration {
                controller.readerDraft = nil
                if controller.unpersistedBufferDocumentID == controller.session.documentID {
                    controller.clearUnpersistedBufferTracking()
                }
                if let docID = controller.session.documentID,
                   let library = controller.store?.library(for: docID.libraryID) {
                    controller.refreshActiveDocumentFilesystemIdentity(for: docID, in: library)
                }
            }
        }
    }

    private func recoverDraft(compareWith disk: LoadedDocument? = nil) {
        guard session.hasRecoverableDraft else { return }
        startDraftAction(requiresIdleSave: true) { controller, generation in
            let result = await controller.session.recoverDraft()
            // A divergent disk revision opens the conflict workspace automatically.
            // If this draft started after the last read, still show the requested pair.
            guard case .recovered(hasConflict: false) = result, let disk,
                  controller.controllerGeneration == generation, controller.isEditing,
                  let store = controller.store, store.currentDocumentID == disk.id,
                  store.loadedDocument?.contentRevision == disk.contentRevision,
                  controller.session.baseRevision == disk.contentRevision else { return }
            store.documentReview.comparison = ReviewBaselineSheet(
                pair: .draft, title: disk.id.fileName, relativePath: disk.id.relativePath, format: disk.format,
                priorText: controller.session.text, currentText: disk.sourceText,
                priorLabel: "Your changes", currentLabel: "Saved file (\(disk.contentRevision.prefix(8)))"
            )
        }
    }

    private func discardDraft() {
        guard session.hasRecoverableDraft else { return }
        startDraftAction(requiresIdleSave: false) { controller, myGeneration in
            let outcome = await controller.session.discardDraft()
            if case .discarded = outcome, controller.controllerGeneration == myGeneration {
                controller.readerDraft = nil
            }
        }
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
            && (activeUnpersistedDocumentID != nil || (pendingCloseTask.isRunning && session.isOpen))
    }

    private func clearUnpersistedBufferTracking() {
        unpersistedBufferDocumentID = nil
        unpersistedBufferErrorMessage = nil
    }

    private func failureDetail(for documentID: DocumentID) -> String {
        session.lastDraftPersistenceError
            ?? session.statusMessage
            ?? "Could not save a recovery copy for “\(documentID.fileName)”."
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
        readerDraft = nil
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
        savedComparisonJump = nil
        let closingDocID = session.documentID ?? openingDocumentID
        let shouldCloseSession = session.isOpen || openingDocumentID != nil || pendingCloseTask.isRunning

        controllerGeneration &+= 1
        isEditing = false
        openingDocumentID = nil
        pendingRenameTargetID = nil
        activeLibraryRootPath = nil
        activeDocumentFilesystemIdentity = nil
        suppressedFallbackRename = nil

        openTask.task?.cancel()
        refreshTask.cancel()
        renameTask.cancel()
        identityRefreshTask.cancel()
        draftActionTask.cancel()
        isDraftActionInFlight = false

        if cancelReturnTask {
            returnTask.cancel()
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

        let previousClose = pendingCloseTask.task
        let session = self.session
        let myToken = pendingCloseTask.advanceToken(documentID: closingDocID)
        pendingCloseCount += 1
        if let closingDocID {
            pendingCloseDocuments[myToken] = closingDocID
        }

        let task = Task<Bool, Never> { @MainActor [weak self] in
            let priorOK = await previousClose?.value ?? true
            let closedOK = await session.close()
            if let self {
                self.pendingCloseCount = max(0, self.pendingCloseCount - 1)
                self.pendingCloseDocuments.removeValue(forKey: myToken)
                let isLatestClose = self.pendingCloseTask.finish(token: myToken)
                self.handleCloseCompletion(
                    closedOK: closedOK,
                    closingDocumentID: closingDocID,
                    isLatestClose: isLatestClose,
                    onClosedBanner: onClosedBanner
                )
            }
            return priorOK && closedOK
        }
        pendingCloseTask.store(task, token: myToken)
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
                    "Kept editor open for “\(retainedID.fileName)” because its recovery copy could not be saved: \(detail)",
                    kind: .warning
                )
            } else {
                store.showBanner(
                    "Could not save a recovery copy for “\(retainedID.fileName)”: \(detail) Your edits are still kept in memory — return to “\(retainedID.fileName)” to recover or save them.",
                    kind: .warning
                )
            }
            return
        }

        clearUnpersistedBufferTracking()
        let fallbackName = closingDocumentID?.fileName ?? "document"
        let detail = session.lastDraftPersistenceError
            ?? session.statusMessage
            ?? "Could not finish removing the recovery copy for “\(fallbackName)”."
        store?.showBanner(detail, kind: .warning)
    }

    func reloadAfterLinkRepair(_ id: DocumentID, saved: EditorSaveReceipt) async {
        guard isEditing, session.documentID == id else { return }
        let outcome = await session.refreshFromDisk(after: saved)
        if case .reloaded = outcome, session.documentID == id, let library = store?.library(for: id.libraryID) {
            refreshActiveDocumentFilesystemIdentity(for: id, in: library)
        }
    }

    private func scheduleExternalRefresh(for documentID: DocumentID, currentRevision: String?) {
        let myGeneration = controllerGeneration
        startTrackedTask(
            .refresh,
            documentID: documentID,
            cancelExisting: true
        ) { controller, _ in
            guard !Task.isCancelled,
                  controller.controllerGeneration == myGeneration,
                  controller.isEditing,
                  controller.session.documentID == documentID else {
                return
            }
            let wasDegraded: Bool
            if !controller.session.isEditable && !controller.session.hasRecoverableDraft {
                wasDegraded = true
            } else if case .failed = controller.session.saveState {
                wasDegraded = true
            } else {
                wasDegraded = false
            }

            let outcome = await controller.session.handleExternalChange(
                for: documentID,
                currentRevision: currentRevision
            )
            guard !Task.isCancelled,
                  controller.controllerGeneration == myGeneration,
                  controller.session.documentID == documentID else {
                return
            }
            switch outcome {
            case .reloaded, .conflictDetected:
                controller.session.dismissReloadNotice(ifRead: controller.store?.currentDocumentReviewState)
                if let library = controller.store?.library(for: documentID.libraryID) {
                    controller.refreshActiveDocumentFilesystemIdentity(for: documentID, in: library)
                }
            case .unchanged:
                let isStillFailed: Bool
                if case .failed = controller.session.saveState {
                    isStillFailed = true
                } else {
                    isStillFailed = false
                }
                if wasDegraded,
                   !isStillFailed,
                   let library = controller.store?.library(for: documentID.libraryID) {
                    controller.refreshActiveDocumentFilesystemIdentity(for: documentID, in: library)
                }
            case .fileMissing, .failed, .ignored:
                break
            }
        }
    }

    private func scheduleOfflineFlushAndRefresh(for documentID: DocumentID) {
        let myGeneration = controllerGeneration
        startTrackedTask(
            .refresh,
            documentID: documentID,
            cancelExisting: true
        ) { controller, _ in
            guard !Task.isCancelled,
                  controller.controllerGeneration == myGeneration,
                  controller.isEditing,
                  controller.session.documentID == documentID else {
                return
            }
            _ = await controller.session.flushDraft()
            guard !Task.isCancelled,
                  controller.controllerGeneration == myGeneration,
                  controller.isEditing,
                  controller.session.documentID == documentID else {
                return
            }
            _ = await controller.session.handleExternalChange(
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
        operationID: UUID? = nil, recoveringSince: Date? = nil,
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
            refreshTask.cancel()
        } else {
            trackedPendingTarget = nil
        }

        let previousTask = externalRenameTask.task
        let myToken = externalRenameTask.advanceToken(documentID: representativeDocID)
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
                _ = self.externalRenameTask.finish(token: myToken)
                if let trackedPendingTarget, self.pendingRenameTargetID == trackedPendingTarget {
                    self.pendingRenameTargetID = nil
                }
            }
            return await self.performReconcileExternalRenames(
                renames, operationID: operationID, recoveringSince: recoveringSince,
                forLibraryID: libraryID
            )
        }

        externalRenameTask.store(task, token: myToken)
        return await task.value
    }

    private func performReconcileExternalRenames(
        _ renames: [DocumentID: DocumentID],
        operationID: UUID? = nil, recoveringSince: Date? = nil,
        forLibraryID libraryID: UUID
    ) async -> Bool {
        _ = await settleTasks(
            forLibraryID: libraryID,
            includeRefresh: false,
            includeExternalRename: false
        )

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

        // A session opened after publication already points at the new catalog.
        if recoveringSince == nil, sessionOwnsLibrary || sessionHasPendingQueueForLibrary {
            return await applyBatchRenamesThroughSession(
                renames, operationID: operationID,
                forLibraryID: libraryID,
                in: store
            )
        }

        return await applyPassiveBatchRenames(renames, operationID: operationID, recoveringSince: recoveringSince, in: store)
    }

    private func applyBatchRenamesThroughSession(
        _ renames: [DocumentID: DocumentID],
        operationID: UUID? = nil,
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
        refreshTask.cancel()

        defer {
            if let expectedSessionNewID, pendingRenameTargetID == expectedSessionNewID {
                pendingRenameTargetID = nil
            }
        }

        let succeeded = await session.handleExternalRenames(renames, operationID: operationID)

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
                ?? "Could not relocate recovery copies after rename."
            store.showBanner(detail, kind: .warning)
            if let operationID { return session.committedDraftRenameID == operationID }
            return didRelocateActiveSession
        }

        return true
    }

    private func applyPassiveBatchRenames(
        _ renames: [DocumentID: DocumentID],
        operationID: UUID?, recoveringSince: Date?,
        in store: AppStore
    ) async -> Bool {
        do {
            let outcomes = try await store.editorDraftStore.applyRenames(renames, operationID: operationID, recoveringSince: recoveringSince)
            updateReaderRecoverableDraftIndicator(after: renames, outcomes: outcomes, in: store)
            if operationID != nil { return true }
            return outcomes.values.contains { outcome in
                if case .relocated = outcome {
                    return true
                }
                return false
            }
        } catch {
            CrashReporting.record(error, operation: "editor_draft_store.reconcile")
            store.showBanner(
                "Could not relocate recovery copies after rename: \(error.localizedDescription)",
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
        guard let currentIndicator = readerDraft?.id else { return }
        if let newID = renames[currentIndicator] {
            if let outcomes {
                if case .relocated = outcomes[currentIndicator],
                   store.currentDocumentID == newID {
                    readerDraft?.id = newID
                } else {
                    readerDraft = nil
                }
            } else if store.currentDocumentID == newID {
                readerDraft?.id = newID
            } else {
                readerDraft = nil
            }
        } else if store.currentDocumentID != currentIndicator {
            readerDraft = nil
        }
    }

    private func refreshActiveDocumentFilesystemIdentity(
        for documentID: DocumentID,
        in library: LibraryRecord
    ) {
        activeDocumentFilesystemIdentity = nil
        let myGeneration = controllerGeneration
        startTrackedTask(
            .identityRefresh,
            documentID: documentID,
            cancelExisting: true
        ) { controller, myToken in
            let identity = await Task.detached(priority: .utility) {
                guard let url = LibraryFileSystem.resolveDocumentURL(for: documentID, in: library) else {
                    return nil as FilesystemIdentity?
                }
                return LibraryFileSystem.fileIdentity(of: url)
            }.value
            guard !Task.isCancelled,
                  controller.identityRefreshTask.token == myToken,
                  controller.controllerGeneration == myGeneration,
                  controller.session.documentID == documentID else {
                return
            }
            controller.activeDocumentFilesystemIdentity = identity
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
        pendingRenameTargetID = newDocumentID
        refreshTask.cancel()

        startTrackedTask(
            .rename,
            documentID: newDocumentID,
            libraryID: library.id,
            cancelExisting: true
        ) { controller, _ in
            defer {
                if controller.pendingRenameTargetID == newDocumentID {
                    controller.pendingRenameTargetID = nil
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

            guard !Task.isCancelled,
                  controller.controllerGeneration == myGeneration,
                  controller.isEditing,
                  controller.session.documentID == oldDocumentID,
                  controller.store?.currentDocumentID == newDocumentID else {
                return
            }

            guard verifiedMove.isRename else {
                // Normal navigation or unrelated selection must never be treated as a filesystem rename.
                controller.closeEditorPreservingDraft(cancelReturnTask: true)
                return
            }

            // A fallback follows only the live document, never the whole queued batch.
            let operation = await controller.store?.reviewInboxStore?.pendingMoveID(from: oldDocumentID, to: newDocumentID)
            guard !Task.isCancelled, controller.controllerGeneration == myGeneration,
                  controller.session.documentID == oldDocumentID, controller.store?.currentDocumentID == newDocumentID else { return }
            let relocated = await controller.session.handleExternalRenames([oldDocumentID: newDocumentID],
                                                                           operationID: operation, partial: true)
            guard !Task.isCancelled,
                  controller.controllerGeneration == myGeneration else {
                return
            }
            if let movedIdentity = verifiedMove.newIdentity,
               controller.session.documentID == newDocumentID {
                controller.activeDocumentFilesystemIdentity = movedIdentity
            }
            guard relocated,
                  controller.isEditing,
                  controller.session.documentID == newDocumentID else {
                return
            }

            _ = await controller.session.handleExternalChange(
                for: newDocumentID,
                currentRevision: nil
            )
        }
    }

    var canInsertAttachment: Bool {
        isEditing && session.isEditable && !session.hasActiveConflict && session.draftRecovery == nil
            && !isReturningToReader && !isDraftActionInFlight && pendingRenameTargetID == nil && !renameTask.isRunning
    }

    var canInsertCitation: Bool {
        isEditing && session.isEditable && !session.hasActiveConflict && session.draftRecovery == nil
            && !isReturningToReader && !isDraftActionInFlight && !isSaveInFlight && !session.saveState.isSaving
    }

    func waitForEditorOpen() async {
        await awaitSettled(.open)
    }

    func waitForDraftProbe() async {
        await awaitSettled(.draftProbe)
    }

    private func probeRecoverableDraftForReader(document: LoadedDocument) {
        guard let store,
              let target = eligibleEditingTarget(in: store), target.document.id == document.id else {
            draftProbeTask.cancel()
            readerDraft = nil
            return
        }

        let targetDocID = document.id
        let fileURL = document.fileURL
        let currentRevision = document.contentRevision
        let draftStore = store.editorDraftStore

        startTrackedTask(
            .draftProbe,
            documentID: targetDocID,
            cancelExisting: true
        ) { controller, probeToken in
            if let pendingClose = controller.pendingCloseTask.task {
                _ = await pendingClose.value
            }

            guard !Task.isCancelled,
                  controller.draftProbeTask.token == probeToken,
                  !controller.isEditing,
                  controller.store?.currentDocumentID == targetDocID else {
                return
            }

            let identity = await Task.detached(priority: .utility) {
                LibraryFileSystem.fileIdentity(of: fileURL)
            }.value

            guard !Task.isCancelled else { return }

            let outcome = await draftStore.restoreOutcome(
                for: targetDocID,
                currentDiskRevision: currentRevision,
                currentFilesystemIdentity: identity,
                library: target.library
            )

            guard !Task.isCancelled,
                  controller.draftProbeTask.token == probeToken,
                  !controller.isEditing,
                  let liveStore = controller.store,
                  liveStore.currentDocumentID == targetDocID,
                  controller.eligibleEditingTarget(in: liveStore)?.document.id == targetDocID else {
                return
            }

            switch outcome {
            case .found(let draft, _) where draft.documentID == targetDocID,
                 .foundRenamed(let draft, _, _) where draft.documentID.libraryID == targetDocID.libraryID:
                controller.readerDraft = (targetDocID, draft.baseRevision)
            default:
                // Only advertise drafts that can be recovered for this document.
                controller.readerDraft = nil
            }
        }
    }

    // MARK: - Private Tracked Task Helpers

    private func withTrackedTask<R>(_ slot: VoidTaskSlot, _ body: (inout TrackedTask<Void>) -> R) -> R {
        switch slot {
        case .open: return body(&openTask)
        case .save: return body(&saveTask)
        case .returnToReader: return body(&returnTask)
        case .draftAction: return body(&draftActionTask)
        case .refresh: return body(&refreshTask)
        case .rename: return body(&renameTask)
        case .draftProbe: return body(&draftProbeTask)
        case .identityRefresh: return body(&identityRefreshTask)
        }
    }

    private func trackedTask(for slot: VoidTaskSlot) -> TrackedTask<Void> {
        withTrackedTask(slot) { $0 }
    }

    private func startTrackedTask(
        _ slot: VoidTaskSlot,
        documentID: DocumentID? = nil,
        libraryID: UUID? = nil,
        cancelExisting: Bool = false,
        onFinish: (@MainActor (AppEditorController) -> Void)? = nil,
        operation: @escaping @MainActor (AppEditorController, UInt64) async -> Void
    ) {
        let myToken = withTrackedTask(slot) {
            $0.advanceToken(documentID: documentID, libraryID: libraryID, cancelExisting: cancelExisting)
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.withTrackedTask(slot, { $0.finish(token: myToken) }) {
                    onFinish?(self)
                }
            }
            await operation(self, myToken)
        }
        withTrackedTask(slot) { $0.store(task, token: myToken) }
    }

    private func awaitSettled(
        _ slot: VoidTaskSlot,
        while predicate: () -> Bool = { true }
    ) async {
        while predicate(), let task = trackedTask(for: slot).task {
            let seenToken = trackedTask(for: slot).token
            if slot == .save { beforeSaveWaitForTesting?(saveTask.documentID) }
            await task.value
            if trackedTask(for: slot).token == seenToken {
                break
            }
        }
    }

    @discardableResult
    private func awaitSettledBool(
        _ readTracked: () -> TrackedTask<Bool>,
        while predicate: () -> Bool = { true }
    ) async -> Bool {
        var allOK = true
        while predicate(), let task = readTracked().task {
            let seenToken = readTracked().token
            let result = await task.value
            allOK = allOK && result
            if readTracked().token == seenToken {
                break
            }
        }
        return allOK
    }

    @discardableResult
    private func settleTasks(
        forLibraryID libraryID: UUID?,
        includeRefresh: Bool,
        includeExternalRename: Bool
    ) async -> Bool {
        var allClosesOK = true

        func matches(_ slot: VoidTaskSlot) -> Bool {
            let tracked = trackedTask(for: slot)
            guard tracked.isRunning else { return false }
            guard let libraryID else { return true }
            if tracked.targets(libraryID: libraryID) {
                return true
            }
            switch slot {
            case .open:
                return openingDocumentID?.libraryID == libraryID
            case .rename:
                return pendingRenameTargetID?.libraryID == libraryID
                    || session.documentID?.libraryID == libraryID
            case .refresh:
                return session.documentID?.libraryID == libraryID
            case .save, .returnToReader, .draftAction, .draftProbe, .identityRefresh:
                return false
            }
        }

        let voidSlots: [VoidTaskSlot] = includeRefresh
            ? [.open, .returnToReader, .draftAction, .save, .rename, .refresh]
            : [.open, .returnToReader, .draftAction, .save, .rename]

        for _ in 0..<8 {
            var awaitedAny = false

            for slot in voidSlots where matches(slot) {
                awaitedAny = true
                await awaitSettled(slot, while: { matches(slot) })
            }

            if includeExternalRename {
                let hasMatchingExternalRename: () -> Bool = {
                    guard let libraryID else { return self.externalRenameTask.isRunning }
                    return self.externalRenameTask.isRunning
                        && self.activeExternalRenameDocuments.values.contains { $0.libraryID == libraryID }
                }
                if hasMatchingExternalRename() {
                    awaitedAny = true
                    _ = await awaitSettledBool({ self.externalRenameTask }, while: hasMatchingExternalRename)
                }
            }

            let hasMatchingPendingClose: () -> Bool = {
                guard let libraryID else { return self.pendingCloseTask.isRunning }
                return self.pendingCloseTask.isRunning
                    && self.pendingCloseDocuments.values.contains { $0.libraryID == libraryID }
            }
            if hasMatchingPendingClose() {
                awaitedAny = true
                let closeOK = await awaitSettledBool({ self.pendingCloseTask }, while: hasMatchingPendingClose)
                allClosesOK = allClosesOK && closeOK
            }

            if !awaitedAny {
                break
            }
        }

        return allClosesOK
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

        guard store.standaloneWindows?.contains(loaded.fileURL) != true,
              loaded.format == .markdown,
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
