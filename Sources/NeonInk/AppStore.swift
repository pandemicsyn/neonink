import AppKit
import Foundation
import NeonInkCore
import NeonInkKit
import NeonInkLinks
import NeonInkRendering
import Observation
import SwiftUI

public enum WorkspaceMiddlePane: Equatable, Sendable {
    case documents
    case search
    case reviewInbox
    case recentlyChanged
}

public enum ReaderInspectorTab: String, CaseIterable, Identifiable, Equatable {
    case outline
    case backlinks
    case review

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .outline: return "Outline"
        case .backlinks: return "Backlinks"
        case .review: return "Review"
        }
    }
}

@MainActor
@Observable
public final class AppStore {
    public let persistence: PersistenceStore
    public let changeMonitor: LibraryChangeMonitor
    public let reviewInboxStore: ReviewInboxStore?
    public let searchCoordinator: SearchIndexCoordinator
    let indexingStatus = LibraryIndexingStatus()
    public let mcpAccessStore: MCPAccessStore
    public let mcpReviewQueue: MCPReviewQueue
    public let privateNoteStore: PrivateNoteStore
    public let sharedCommentStore: SharedCommentStore
    public private(set) var revisionReviewStore: RevisionReviewStore?
    @ObservationIgnored private var revisionOpenTask: Task<Void, Never>?
    public let editorDraftStore: EditorDraftStore
    let looseDrafts: EditorDraftStore
    weak var standaloneWindows: MarkdownWindows?
    @ObservationIgnored weak var incomingFiles: FileOpenQueue?
    var passageResearch: PassageResearch?
    var readerContainerWidth: CGFloat = 720
    var researchCoversReader: Bool { passageResearch != nil && readerContainerWidth < 760 }
    public let passageSelection = PassageSelectionController()

    let reviewDraftSession = ReviewInspectorDraftSession()
    @ObservationIgnored lazy var documentReview = DocumentReviewController(store: self)
    @ObservationIgnored lazy var sourceEditor = AppEditorController(store: self)

    public var reviewStoreErrorMessage: String?
    public var revisionReviewStoreErrorMessage: String?

    let welcomeFlow: WelcomeFlow
    public var libraries: [LibraryRecord] = [] {
        didSet {
            creation?.validate(libraries)
            validateNoteLocations()
            collectionRegistrationChanged()
        }
    }

    private(set) var documentLocations = DocumentLocations()
    private(set) var documentCatalogRevision: UInt64 = 0
    private(set) var documentInventoryRevision: UInt64 = 0
    private(set) var libraryCatalogRevisions: [UUID: UInt64] = [:]
    private(set) var libraryInventoryRevisions: [UUID: UInt64] = [:]
    private var catalogItems: [UUID: [DocumentItem]] = [:]
    public var documentsByLibrary: [UUID: [DocumentItem]] {
        get { catalogItems }
        set {
            let oldValue = catalogItems
            catalogItems = newValue
            if let notice = documentDownload, notice.phase != .waiting {
                let id = notice.request.id
                if newValue[id.libraryID]?.first(where: { $0.id == id })?.isCloudOnly == false,
                   oldValue[id.libraryID]?.first(where: { $0.id == id })?.isCloudOnly == true {
                    documentDownload?.phase = .ready
                }
            }
            for id in Set(oldValue.keys).union(newValue.keys) where oldValue[id] != newValue[id] {
                wikiIndexes[id] = nil
                libraryCatalogRevisions[id, default: 0] &+= 1
                libraryInventoryRevisions[id, default: 0] &+= 1
            }
            documentLocations.update(from: oldValue, to: newValue)
            documentCatalogRevision &+= 1
            documentInventoryRevision &+= 1
        }
    }

    var choosingLibraryFor: LibraryCreation?
    var newNoteTitle: NewNoteTitle?
    var newNotePermit: LibraryCreationPermit?
    @ObservationIgnored var newNoteTask: Task<Void, Never>?
    let noteDrafts: NoteDrafts
    @ObservationIgnored lazy var collectDependencies = CollectDependencies(research: researchService) { [weak self] id in
        guard let self else { return .unavailable }
        let service = researchService
        guard !service.storageFailed, !service.changingKey else { return .unavailable }
        guard service.enabled(for: id), service.hasKey else { return .off }
        if service.estimatedMills >= service.limitCents * 10 { return .budgetReached }
        return canUseExa(for: id) ? .available : .unavailable
    }

    var collectDraft: CollectDraft? {
        didSet { if oldValue !== collectDraft { oldValue?.cancel() } }
    }

    var creation: FolderCreationDraft?
    public var folderTreesByLibrary: [UUID: [FolderNode]] = [:]
    public var offlineLibraryIDs: Set<UUID> = [] {
        didSet {
            validateNoteLocations()
            if oldValue != offlineLibraryIDs { refreshCollection() }
        }
    }

    public var scanningLibraryIDs: Set<UUID> = []

    let collectionResults = CollectionResults()
    package private(set) var savedSearches: [SavedSearch] = []
    var favorites: [DocumentID: DocumentFavorite] = [:]
    var trashedFavorites: [DocumentID: DocumentFavorite] = [:]
    public var selectedSidebar: SidebarSelection = .allLibraries {
        didSet {
            if selectedSidebar != oldValue {
                if let tour = welcomeFlow.tour, selectedSidebar.libraryID != tour.sampleID {
                    leaveFieldNotesTour()
                }
                leaveItemContext()
                refreshCollection(reset: true)
            }
        }
    }

    public var middlePane: WorkspaceMiddlePane = .documents {
        didSet {
            guard middlePane != oldValue else { return }
            if middlePane != .documents { leaveFieldNotesTour() }
            refreshCollection()
            leaveItemContext()
            if middlePane != .documents { noteDrafts.park() }
            if middlePane == .recentlyChanged {
                recentChanges.ensureFresh()
            } else if oldValue == .recentlyChanged {
                recentChanges.cancelRefresh()
            }
        }
    }

    var focusFirstResultIn: UUID?
    public var listFilterQuery: String = ""
    private(set) var searchOrigin: WorkspaceMiddlePane = .documents
    @ObservationIgnored weak var itemReaderWindow: NSWindow?
    @ObservationIgnored var pendingMove: (libraryID: UUID, task: Task<LinkImpact.MoveResult, Error>)?
    var applyingItemScans: [UUID: Int] { snapshots.applying }
    var pendingItemScans: [UUID: LibrarySnapshot] {
        get { snapshots.pending }
        set { snapshots.pending = newValue }
    }

    var itemFeedback = ItemFeedback()
    var focusedLibraryItem: LibraryTarget?
    var focusedCollection: UUID?
    var collectionRequest: CollectionRequest?
    @ObservationIgnored var pendingFolderFocus: Task<Void, Never>?
    var organizingItem = false
    var lastTrashedItem: LibraryItemPlan.TrashReceipt?
    var documentsCursor: DocumentID?
    var expandedLibraryIDs: Set<UUID> = []
    var expandedFolderIDs: Set<String> = []
    let backlinkNavigation = BacklinkNavigation()
    var wikiIndexes: [UUID: Task<WikiIndex, Never>] = [:]
    var wikiTask: Task<Void, Never>?
    @ObservationIgnored let linkFeedback = LinkFeedback()
    @ObservationIgnored var navigationDestination: NavigationEntry?
    var pendingLinkChoice: LinkChoice?
    let recentCursor = DocumentListSelection<RecentlyChangedRowItem>()
    var searchCursor: SearchCursor?
    var selectTransferredQuery = false
    var tagInventoryRevision = 0
    private(set) var searchIndexRevision = 0
    private(set) var libraryIndexRevisions: [UUID: LibraryIndexUpdates.Revisions] = [:]
    @ObservationIgnored private var pendingIndexUpdates: [UUID: LibraryIndexUpdates] = [:]

    func tagRevision(in libraryID: UUID?) -> Int {
        libraryID.map { libraryIndexRevisions[$0]?.tags ?? 0 } ?? tagInventoryRevision
    }

    func collectionIndexRevision(for search: SavedSearch) -> Int {
        guard search.needsIndex else { return 0 }
        let query = DocumentSearchQuery(parsing: search.query)
        return search.connected(libraries, offline: offlineLibraryIDs).reduce(0) {
            max($0, libraryIndexRevisions[$1.id]?.revision(for: query) ?? 0)
        }
    }

    var queryFocusRequest = 0
    private var searchDestination: SearchResultRowItem?
    @ObservationIgnored private var resumeDestination: NavigationEntry?
    private var pendingLivePreviewID: DocumentID?
    private var openingInEditorID: DocumentID?
    @ObservationIgnored let readerHandoff = ReaderHandoff()
    var showOnlyChangesSinceReading = false

    public var isReviewInboxSelected: Bool {
        middlePane == .reviewInbox
    }

    public var isSearchSelected: Bool {
        middlePane == .search
    }

    public var isRecentlyChangedSelected: Bool {
        middlePane == .recentlyChanged
    }

    // MARK: - M2 Full-Text Search & Backlinks UI State

    public var searchQuery: String = "" { didSet { if oldValue != searchQuery { searchCursor = nil } } }
    public var searchScope: FullTextSearchScope = .allLibraries { didSet { if oldValue != searchScope { searchCursor = nil } } }
    public var searchState: FullTextSearchState = .idle {
        didSet {
            // Searching and rebuilding have no rows, but the match may still exist.
            if case .results(let rows) = searchState {
                searchCursor = SearchCursor.reconcile(searchCursor, with: rows)
            }
        }
    }

    private(set) var searchTotal: Int?
    public var isRebuildingSearchIndex: Bool = false
    public var backlinksState: BacklinksPanelState = .noDocumentSelected
    public var selectedInspectorTab: ReaderInspectorTab = .outline

    @ObservationIgnored lazy var inbox = ReviewInboxController(store: reviewInboxStore) { [weak self] in
        guard let self else { return .init() }
        return .init(documentID: currentDocumentID, revision: currentDocumentRevision,
                     inboxVisible: isReviewInboxSelected && !isDistractionFree)
    }

    var recentFeed: [RecentlyChangedRowItem] {
        recentChanges.feed(changed: showOnlyChangesSinceReading ? changedSinceReading : nil)
    }

    var renamingLibrary: LibraryRecord?
    var renameDraft = ""
    var libraryPendingRemoval: LibraryRecord?
    public var exclusionsEditorLibrary: LibraryRecord?
    @ObservationIgnored let diagramWindows = DiagramWindows()
    var activeSTLPreview: STLPreviewRequest?

    let recentChanges = RecentlyChangedStore()

    // MARK: - M3 MCP Access & Library Sharing UI State

    @ObservationIgnored lazy var researchService = makeResearchService()
    @ObservationIgnored lazy var usage = UsageHistory(stateURL: persistence.fileURL)
    @ObservationIgnored lazy var savedCommands = SavedCommandStore(stateURL: persistence.fileURL)
    @ObservationIgnored lazy var suggestionService = makeSuggestionService()
    @ObservationIgnored lazy var agentServer = AgentServerModel(store: self)
    @ObservationIgnored var lastSharedCatalog: [MCPSharedLibrarySummary] = []

    public var mcpAccessLevelsByLibrary: [UUID: MCPAccessLevel] = [:]
    var automaticReviewLibraryIDs: Set<UUID> = []
    public var mcpGrantStatusesByLibrary: [UUID: MCPGrantStatus] = [:]
    public var mcpAccessStoreError: MCPAccessError?
    public var mcpAccessStoreErrorMessage: String?
    public var sharingEditorLibrary: LibraryRecord?

    public var canResetMCPAccessGrants: Bool {
        mcpAccessStoreError == .invalidGrantState
    }

    public var searchLibraryOptions: [SearchLibraryOption] {
        personalLibraries.map { SearchLibraryOption(id: $0.id, displayName: libraryLabel(for: $0.id), isOffline: offlineLibraryIDs.contains($0.id)) }
    }

    // MARK: - Reader & Changes Comparison State

    public var currentDocumentID: DocumentID? {
        didSet {
            if currentDocumentID != oldValue {
                if let currentDocumentID, let tour = welcomeFlow.tour, currentDocumentID.libraryID != tour.sampleID {
                    leaveFieldNotesTour()
                }
                retainCollectionRow(currentDocumentID)
                if newNoteTitle?.id != currentDocumentID { newNoteTitle = nil }
                wikiTask?.cancel()
                linkFeedback.clear()
                if let currentDocumentID, let target = focusedLibraryItem, !target.folder, target.id != currentDocumentID { invalidateItemFocus() }
                backlinkNavigation.reset()
                pendingLinkChoice = nil
                dismissedChangeRevision = nil
                readingDocumentDidChange()
            }
        }
    }

    @ObservationIgnored lazy var folds = MarkdownFoldState(store: self)
    private let pipeline = DocumentPipeline()
    public var currentDocumentRevision: String? {
        get { pipeline.revision }
        set { pipeline.revision = newValue }
    }

    private var loadedDocumentComparison: DocumentChangeComparisonContext?
    // Saving may finish after the reader has moved on to another document.
    var pendingEditorSaves: [DocumentID: EditorSaveReceipt] = [:]
    private var dismissedChangeRevision: String?

    /// Keep an unconfirmed comparison out of the reader, editor, and menus.
    /// A different file with the same bytes can still need this comparison.
    public var currentDocumentComparison: DocumentChangeComparisonContext? {
        get {
            guard let comparison = loadedDocumentComparison,
                  comparison.currentRevision != pendingEditorSaves[comparison.documentID]?.revision else { return nil }
            return comparison
        }
        set {
            loadedDocumentComparison = newValue
            // Autosave can invalidate a comparison while its sheet is open.
            // Release workspace shortcuts even if SwiftUI dismisses it for us.
            if !canCompareCurrentDocumentChanges { isDocumentChangesPresented = false }
        }
    }

    var readerChangeNotice: DocumentChangeComparisonContext? {
        guard let comparison = currentDocumentComparison,
              comparison.documentID == currentDocumentID,
              comparison.currentRevision == currentDocumentRevision,
              comparison.currentRevision != dismissedChangeRevision else { return nil }
        if let state = currentDocumentReviewState, state.id == comparison.documentID,
           state.currentRevision == comparison.currentRevision, state.isCurrentRevisionRead {
            return nil
        }
        return comparison
    }

    func dismissReaderChangeNotice() {
        dismissedChangeRevision = readerChangeNotice?.currentRevision
    }

    public var isDocumentChangesPresented: Bool = false
    public var loadedDocument: LoadedDocument? {
        get { pipeline.document }
        set { pipeline.document = newValue }
    }

    public var renderedDocument: RenderedMarkdownDocument? { pipeline.rendering.document }
    public var renderedDocumentBinding: RenderedDocumentBinding? { pipeline.rendering.binding }
    public var isLoadingDocument: Bool {
        get { pipeline.isLoading }
        set { pipeline.isLoading = newValue }
    }

    public var isRenderingDocument: Bool {
        get { pipeline.rendering.isRendering }
        set { pipeline.rendering.isRendering = newValue }
    }

    public func currentRenderedDocument(for loaded: LoadedDocument) -> RenderedMarkdownDocument? {
        pipeline.rendering.current(for: loaded)
    }

    public var canCompareCurrentDocumentChanges: Bool {
        currentDocumentComparison?.canDisplayDiff == true
    }

    public private(set) var presentationState: DocumentPresentationState = DocumentPresentationState()
    public var showOutline = false
    var pinnedInspector: ReaderInspectorTab? {
        didSet {
            if pinnedInspector != oldValue { scheduleSave() }
        }
    }

    func selectInspector(_ tab: ReaderInspectorTab, pin: Bool = false) {
        closeResearch(restore: false)
        isDistractionFree = false
        selectedInspectorTab = tab
        showOutline = true
        if pin { pinnedInspector = tab }
        if tab == .backlinks { refreshBacklinksForCurrentDocument() }
    }

    func hideInspector() {
        closeResearch(restore: false)
        showOutline = false
        pinnedInspector = nil
    }

    private var focusOrigin: NavigationEntry?
    public var isDistractionFree: Bool = false {
        didSet {
            guard oldValue != isDistractionFree else { return }
            if isDistractionFree {
                focusOrigin = currentDocumentID.map { NavigationEntry(documentID: $0, anchor: currentLiveAnchor) }
                pendingScrollTarget = .anchor(currentLiveAnchor)
                scrollRequestRevision &+= 1
            } else {
                defer { focusOrigin = nil }
                guard !isPresentingWhatsNew, let origin = focusOrigin, let anchor = origin.anchor, currentDocumentID == origin.documentID,
                      !sourceEditor.isEditing else { return }
                currentLiveAnchor = anchor
                restoreReadingPosition(anchor)
                scrollRequestRevision &+= 1
            }
        }
    }

    public var presentationMode: ReaderPresentationMode {
        presentationState.presentationMode(for: loadedDocument)
    }

    public var showSourceView: Bool {
        presentationMode.isSourceMode
    }

    public var canToggleSourceView: Bool {
        presentationState.canToggleSourceView(for: loadedDocument)
    }

    public var isViewingIsolatedHTML: Bool {
        presentationMode.isIsolatedHTML
    }

    var showsTagBrowser = false
    public var isQuickOpenPresented: Bool = false
    /// A failed save can raise a recovery notice while Quick Open is still
    /// holding unsaved text. A competing sheet can discard that work or
    /// cancel the pending quit between dismissing Quick Open and termination.
    var visibleDraftNotice: NoteDrafts.RecoveryNotice? {
        isQuickOpenPresented || quitAfterQuickOpen ? nil : noteDrafts.launchNotice
    }

    var hasQuickOpenTranscript = false
    var hasQuickOpenAddition = false
    var needsQuickOpenQuitConfirmation: Bool {
        isQuickOpenPresented && (hasQuickOpenTranscript || hasQuickOpenAddition)
    }

    var quitAfterQuickOpen = false
    var quickOpenQuitRequest = 0
    @ObservationIgnored weak var editorAfterQuickOpen: NSTextView?
    var chooseFolderAfterQuickOpen = false
    @ObservationIgnored var savedCommandRequest: SavedCommandRequest?
    @ObservationIgnored var readingAfterQuickOpen: SavedCommand?
    var showsGettingStarted = false
    var showsSampleQuestion = false
    var showsKeyboardHelp = false
    var showsVaultImport = false
    var showsBearImport = false
    var vaultFolderReveal: DocumentID?
    var requestsPrivacySettings = false

    var quickOpenCatalog: QuickOpenCatalog {
        let scope = documentScope.libraryID
        let includeSample = scope != nil && scope == sampleLibrary?.id
        let available = welcomeFlow.tour?.step == .find ? browsingLibraries : (includeSample ? libraries : personalLibraries)
        return QuickOpenCatalog(libraries: available, offlineLibraryIDs: offlineLibraryIDs, libraryID: scope,
                                inventoryRevision: documentInventoryRevision, documentsByLibrary: documentsByLibrary,
                                documentLocations: documentLocations)
    }

    func openQuickOpenResult(_ id: DocumentID) {
        isQuickOpenPresented = false
        if researchCoversReader { closeResearch(restore: false) }
        if welcomeFlow.tour?.step == .find { openTourNote(id) } else { openDocument(id) }
    }

    func quickOpen() {
        guard canPresentWorkspaceSheet, itemReaderWindow?.attachedSheet == nil else { return }
        if welcomeFlow.tour?.step == .ask {
            showsSampleQuestion = true
            return
        }
        savedCommandRequest = nil
        isQuickOpenPresented = true
    }

    var requestsAppearanceSettings = false
    public var availableUpdate: AvailableUpdateReminder?
    @ObservationIgnored public var onOpenAvailableUpdate: (@MainActor () -> Void)?

    public func openAvailableUpdate() {
        onOpenAvailableUpdate?()
    }

    // MARK: - What's New State

    public internal(set) var currentAppVersion: String?
    public internal(set) var whatsNewUpgradeState: WhatsNewUpgradePromptState = WhatsNewUpgradePromptState()
    public var isPresentingWhatsNew: Bool = false
    public internal(set) var whatsNewDocument: LoadedDocument?
    public internal(set) var whatsNewRenderedDocument: RenderedMarkdownDocument?
    public internal(set) var whatsNewRenderedDocumentBinding: RenderedDocumentBinding?
    public internal(set) var whatsNewErrorMessage: String?
    @ObservationIgnored var whatsNewRenderTask: Task<Void, Never>?
    @ObservationIgnored var whatsNewContentWidth: CGFloat?

    public var shouldShowWhatsNewSidebarEntry: Bool {
        guard let pending = whatsNewUpgradeState.pendingWhatsNewVersion,
              !pending.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        if let current = currentAppVersion {
            return pending == current
        }
        return true
    }

    public var whatsNewVersionDisplayLabel: String? {
        WhatsNewReleaseNotes.displayVersionLabel(
            for: whatsNewUpgradeState.pendingWhatsNewVersion ?? currentAppVersion
        )
    }

    let find = ReaderFindStore()

    public var activeHeadingID: String?
    public var pendingScrollTarget: ScrollTarget? {
        get { find.scroll.target }
        set { find.scroll.target = newValue }
    }

    let banners = BannerStore()
    public var statusBanner: StatusBanner? {
        get { banners.statusBanner }
        set { banners.statusBanner = newValue }
    }

    let history = ReaderHistory()
    public var backHistory: [NavigationEntry] { history.backHistory }
    public var forwardHistory: [NavigationEntry] { history.forwardHistory }

    let themes: AppearanceStore
    public var appearance: AppearancePreferences {
        get { themes.appearance }
        set { themes.appearance = newValue }
    }

    /// Latest measured width of the reader text container (clamped to the active layout width).
    public var lastReaderContentWidth: CGFloat = 720

    public var scrollRequestRevision: Int {
        get { find.scroll.revision }
        set { find.scroll.revision = newValue }
    }

    public typealias RenderedDocumentBinding = ReaderRenderBinding
    public typealias ScrollTarget = ReaderScroll.Target

    private struct PendingReloadAnchorRemap {
        let priorContext: ReadingAnchorContext
        let priorSnapshot: AnchorDocumentSnapshot
    }

    @ObservationIgnored var checkpoints: LibraryCheckpointStore
    @ObservationIgnored var checkpointGenerations: [UUID: UUID] = [:]
    @ObservationIgnored var needsFullCheckpoint: Set<UUID> = []
    @ObservationIgnored var workspaceMoves: [UUID: WorkspaceMoveReceipt] = [:]
    @ObservationIgnored var recoveringMoves: Set<UUID> = []
    var libraryBaselines: [UUID: LibraryBaseline] = [:]
    private let snapshots = LibrarySnapshotCoordinator()
    @ObservationIgnored private var reviewNeedsFullSync = Set<UUID>()
    private(set) var favoriteSnapshotRevision: UInt64 = 0
    /// Reconnects that haven't finished reopening the selected note. Two can overlap for one library.
    private(set) var reconnecting: [UUID: Int] = [:]
    func isPublishingSnapshot(for id: UUID) -> Bool { snapshots.applying[id, default: 0] > 0 }
    var latestSnapshotsByLibrary: [UUID: LibrarySnapshot] {
        get { snapshots.latest }
        set {
            snapshots.latest = newValue
            documentInventoryRevision &+= 1
            favoriteSnapshotRevision &+= 1
        }
    }

    var activeLoadToken: UInt64 { pipeline.token }
    private var pendingDiagram: (token: UInt64, origin: DiagramWindowOrigin)?
    private var pendingLinkHeading: (token: UInt64, heading: NoteLink.Heading)?
    private var pendingChangeJump: (token: UInt64, revision: String, scroll: Int, offset: Int)?
    private var pendingHeadingCheck: (loadToken: UInt64, slug: String)?
    var inboxReads: InboxReadState { pipeline.inboxReads }
    private var deferredReadReceipt: DeferredReadReceipt? {
        get { inboxReads.deferred }
        set { inboxReads.deferred = newValue }
    }

    var hasPendingViewReceipt: Bool { pipeline.receipt != nil }
    var hasDeferredReadReceipt: Bool { deferredReadReceipt != nil }

    private let searchSession: SearchSessionController
    var pendingFullSearchResyncLibraryIDs: Set<UUID> = []

    struct WorkspaceUnavailable: LocalizedError {
        var errorDescription: String? {
            "We couldn’t load your library list. Quit Neon Ink and restore your app data from a backup or try a newer version."
        }
    }

    let workspaceError: WorkspaceUnavailable?
    private var pendingLibraryRemovals: Set<UUID>
    private var didLoadAuthoritativeStateOnLaunch: Bool = false
    var monitoringGeneration: UInt64 = 0
    private var monitorEventsTask: Task<Void, Never>?
    private var monitoringReadyTask: Task<Void, Never>?
    static let maxMCPCatchUpRescanAttemptsPerRequest = 1

    @ObservationIgnored var mcpQueueWarningID: UUID?
    var mcpReviewQueueMonitorTask: Task<Void, Never>?
    var mcpRescanScheduledLibraryIDs: Set<UUID> = []
    var mcpRescanTasks: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
    var mcpCatchUpRescanAttemptsByLibrary: [UUID: [String: Int]] = [:]
    var humanSaveRescanTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var humanSavePendingDirtyPaths: [UUID: Set<String>] = [:]
    var blockedMismatchedRootByLibrary: [UUID: M4BlockedRootState] = [:]
    @ObservationIgnored var cleanReplacementResetState: [UUID: M4CleanReplacementResetStage] = [:]
    /// A replacement folder that couldn't be saved. The monitor already holds its files,
    /// so a plain rescan would report no change and never try saving again.
    @ObservationIgnored var librariesNeedingFreshScan: Set<UUID> = []
    @ObservationIgnored var cleanReplacementResetTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var blockedStopMonitoringTasks: [UUID: Task<Void, Never>] = [:]
    var restoreOnLaunchTask: Task<Void, Never>?
    var lastMonitoringTask: Task<Void, Never>?
    var lastRemoveLibraryTask: Task<Void, Never>?
    private var activeRemoveLibraryTasks: [UUID: Task<Void, Never>] = [:]
    var lastSearchSyncTask: Task<Void, Never>?

    public var hasPendingLibraryRemovalCleanup: Bool {
        !activeRemoveLibraryTasks.isEmpty
    }

    var documentDownload: DocumentDownload?
    private var pendingOpen: DocumentOpenRequest?
    private var pendingOpenID: DocumentID? { pendingOpen?.id }
    var hasPendingReaderOpen: Bool { pendingOpenID != nil }
    private var openPreflightTask: Task<Void, Never>?
    private var documentLoadTask: Task<Void, Never>? { pipeline.task }
    var loadTask: Task<Void, Never>? { openPreflightTask ?? documentLoadTask }
    var renderTask: Task<Void, Never>? { pipeline.rendering.task }
    private var persistTask: Task<Void, Never>?
    let readingPositions: ReadingPositions
    var currentLiveAnchor: ReadingAnchor = ReadingAnchor()
    @ObservationIgnored var readingPositionUnresolved = false
    @ObservationIgnored private var renamedReadingDocument: DocumentID?
    var displayedReadingDocument: DocumentID? { renamedReadingDocument ?? loadedDocument?.id }

    public init(
        persistence: PersistenceStore = PersistenceStore(),
        changeMonitor: LibraryChangeMonitor = LibraryChangeMonitor(),
        reviewInboxStore: ReviewInboxStore? = nil,
        searchIndex: SearchIndex? = nil,
        mcpAccessStore: MCPAccessStore? = nil,
        autoLaunchRestore: Bool = true,
        currentAppVersion: String? = WhatsNewReleaseNotes.currentAppVersion(
            infoDictionary: Bundle.main.infoDictionary ?? [:]
        )
    ) {
        let loadResult = persistence.launchState()
        workspaceError = loadResult == .invalid ? WorkspaceUnavailable() : nil
        noteDrafts = NoteDrafts(state: persistence.fileURL)
        self.persistence = persistence
        checkpoints = LibraryCheckpointStore(persistence: persistence)
        readingPositions = ReadingPositions(persistence: persistence)
        self.changeMonitor = changeMonitor
        let resolvedAccessStore = mcpAccessStore ?? MCPAccessStore(stateURL: persistence.fileURL)
        self.mcpAccessStore = resolvedAccessStore
        self.mcpReviewQueue = MCPReviewQueue(stateURL: resolvedAccessStore.stateURL)
        self.privateNoteStore = PrivateNoteStore(stateURL: persistence.fileURL)
        self.sharedCommentStore = SharedCommentStore(stateURL: persistence.fileURL)
        self.editorDraftStore = EditorDraftStore(stateURL: persistence.fileURL)
        self.looseDrafts = EditorDraftStore(stateURL: persistence.fileURL.deletingLastPathComponent().appendingPathComponent("Standalone/state.json"))
        let coordinator = SearchIndexCoordinator(
            databaseURL: persistence.searchDatabaseURL,
            initialIndex: searchIndex,
            onProgress: indexingStatus.receive
        )
        self.searchCoordinator = coordinator
        self.searchSession = SearchSessionController(coordinator: coordinator)
        if let reviewInboxStore {
            self.reviewInboxStore = reviewInboxStore
            self.reviewStoreErrorMessage = nil
        } else {
            do {
                self.reviewInboxStore = try ReviewInboxStore(
                    storageDirectoryURL: persistence.reviewStorageDirectoryURL
                )
                self.reviewStoreErrorMessage = nil
            } catch {
                self.reviewInboxStore = nil
                CrashReporting.record(error, operation: "review_store.open")
                self.reviewStoreErrorMessage = "Neon Ink couldn’t open your Inbox. Quit and reopen Neon Ink to try again."
            }
        }

        let snapshot: AppStateSnapshot
        switch loadResult {
        case .loaded(let decoded):
            snapshot = decoded
            self.didLoadAuthoritativeStateOnLaunch = true
        case .missing, .invalid:
            snapshot = AppStateSnapshot()
            self.didLoadAuthoritativeStateOnLaunch = false
        }
        pendingLibraryRemovals = snapshot.pendingLibraryRemovals
        workspaceMoves = snapshot.workspaceMoves.filter { id, receipt in
            snapshot.libraries.contains { $0.id == id && receipt.belongs(to: $0) }
        }
        // A pre-tour snapshot belongs to a returning user, even with no folders left.
        self.welcomeFlow = WelcomeFlow(
            isComplete: !snapshot.libraries.isEmpty || (snapshot.welcomeCompleted ?? (loadResult != .missing)),
            sampleCopy: snapshot.sampleCopy
        )
        self.libraries = snapshot.libraries
        self.selectedSidebar = snapshot.selectedSidebar
        self.savedSearches = snapshot.savedSearches
        self.favorites = snapshot.favorites
        self.currentDocumentID = snapshot.currentDocument
        if let id = snapshot.currentDocument, let mode = snapshot.currentMarkdownMode.flatMap(MarkdownWorkspaceMode.init(rawValue:)) {
            resumeDestination = NavigationEntry(documentID: id, anchor: nil, mode: mode)
        }
        self.themes = AppearanceStore(appearance: snapshot.appearance, banners: banners)
        if let value = snapshot.pinnedInspector, let tab = ReaderInspectorTab(rawValue: value) {
            self.pinnedInspector = tab
            self.selectedInspectorTab = tab
            self.showOutline = true
        }
        self.currentAppVersion = currentAppVersion
        var upgradeState = WhatsNewUpgradePromptState(
            lastSeenAppVersion: snapshot.lastSeenAppVersion,
            pendingWhatsNewVersion: snapshot.pendingWhatsNewVersion
        )
        let upgradeStateChanged = upgradeState.reconcileOnLaunch(
            currentVersion: currentAppVersion,
            hadExistingState: self.didLoadAuthoritativeStateOnLaunch
        )
        self.whatsNewUpgradeState = upgradeState
        for (id, receipt) in workspaceMoves where !receipt.deferred.isEmpty {
            readingPositions.setDeferred(receipt.deferred, in: id)
        }
        pipeline.documentChanged = { [weak self] in
            guard let self else { return }
            renamedReadingDocument = nil
            find.clearMatches()
            let waiting = loadedDocument.map { $0.canRenderRichMarkdown && pipeline.rendering.current(for: $0) == nil } ?? false
            folds.refresh(loadedDocument, editor: sourceEditor.isEditing ? sourceEditor.session : nil, waitForRender: waiting)
        }
        pipeline.rendering.documentChanged = { [weak self] in
            guard let self else { return }
            linkFeedback.clear()
        }
        pipeline.rendering.didFinish = { [weak self] rendered in
            guard let self, let loadedDocument, loadedDocument.id == rendered.id,
                  loadedDocument.contentRevision == rendered.contentRevision, loadedDocument.dialect == rendered.dialect else { return }
            folds.readerReady(loadedDocument)
        }
        themes.systemColorScheme = Self.detectSystemAppearance()
        readingPositions.onWriteError = { [weak self] error in
            CrashReporting.record(error, operation: "reading_positions.save")
            self?.showBanner("Neon Ink couldn’t save your place. It’ll try again the next time you scroll or switch notes.", kind: .warning)
        }
        themes.saveImmediately = { [weak self] in self?.saveImmediately() }
        themes.reRenderPreservingAnchor = { [weak self] in self?.reRenderPreservingAnchor() }
        recentChanges.activity = AgentEditStore(stateURL: resolvedAccessStore.stateURL)
        recentChanges.isVisible = { [weak self] in self?.middlePane == .recentlyChanged }
        recentChanges.libraryOptions = { [weak self] in self?.searchLibraryOptions ?? [] }
        recentChanges.currentCatalog = { [weak self] in
            guard let self else { return .init() }
            return .init(snapshots: self.latestSnapshotsByLibrary, libraries: self.personalLibraries, documentsByLibrary: self.documentsByLibrary, offlineLibraryIDs: self.offlineLibraryIDs)
        }
        find.searchableText = { [weak self] in self?.searchableReaderText() }
        find.willNavigate = { [weak self] in self?.sourceEditor.cancelReaderJump() }
        welcomeFlow.onComplete = { [weak self] in self?.saveImmediately() }
        configureSearchSessionCallbacks()
        refreshCollection(reset: true)
        refreshMCPAccessState()
        if upgradeStateChanged, loadResult != .invalid, self.didLoadAuthoritativeStateOnLaunch || autoLaunchRestore {
            scheduleSave()
        }

        if case .folder(let id, let path) = selectedSidebar {
            expandDestination(libraryID: id, directory: path)
        }

        // Quarantine interrupted replacements before any launch drain or Inbox refresh.
        for library in snapshot.libraries {
            guard let reset = library.pendingReviewReset else { continue }
            clearStaleStateAfterCleanRootReplacement(
                for: library.id, restartMonitor: false, queueAlreadyReset: reset == .inboxOnly
            )
        }

        if autoLaunchRestore {
            restoreOnLaunch()
        } else {
            do {
                revisionReviewStore = try RevisionReviewStore(stateURL: persistence.fileURL)
            } catch {
                recordRevisionOpenFailure(error)
            }
        }
    }

    public static func detectSystemAppearance() -> ThemeAppearance {
        let match = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        return match == .darkAqua ? .dark : .light
    }

    public var activeThemeSnapshot: ResolvedThemeSnapshot { themes.activeThemeSnapshot }
    public var activeColors: ThemePaletteColors { themes.activeColors }
    public var preferredSwiftUIColorScheme: ColorScheme { themes.preferredSwiftUIColorScheme }

    // MARK: - Launch, Monitoring & Persistence

    private func recordRevisionOpenFailure(_ error: Error) {
        CrashReporting.record(error, operation: "revision_review_store.open")
        revisionReviewStoreErrorMessage = "Neon Ink couldn’t open your review history and approvals. Quit and reopen Neon Ink to try again."
    }

    /// Share one open across replacement restore tasks, early scans and removal cleanup.
    private func startRevisionOpenIfNeeded() {
        guard revisionReviewStore == nil, revisionReviewStoreErrorMessage == nil, revisionOpenTask == nil else { return }
        revisionOpenTask = Task { [weak self, stateURL = persistence.fileURL] in
            guard !Task.isCancelled else { return }
            do {
                let store = try await RevisionReviewStore.open(stateURL: stateURL)
                guard !Task.isCancelled else { return }
                self?.revisionReviewStore = store
            } catch {
                guard !Task.isCancelled else { return }
                self?.recordRevisionOpenFailure(error)
            }
            self?.revisionOpenTask = nil
        }
    }

    public func restoreOnLaunch() {
        restoreOnLaunchTask?.cancel()
        let generation = monitoringGeneration
        let monitoringReady = ensureMonitoringEventLoopStarted()
        startRevisionOpenIfNeeded()
        let launchLoadToken = activeLoadToken

        let libsToMonitor = libraries
        inbox.awaitingInitialScan = Set(libsToMonitor.map(\.id))
        for lib in libsToMonitor {
            scanningLibraryIDs.insert(lib.id)
        }

        restoreOnLaunchTask = Task { [weak self, revisionOpenTask] in
            await revisionOpenTask?.value
            guard let self, !Task.isCancelled, self.monitoringGeneration == generation else { return }
            self.startMCPReviewQueueMonitoring()
            if self.activeLoadToken == launchLoadToken, self.pendingOpenID == nil {
                self.restoreLaunchDocument()
            }
            let warnings = [self.workspaceError?.localizedDescription, self.reviewStoreErrorMessage, self.revisionReviewStoreErrorMessage]
                .compactMap { $0 }
            if !warnings.isEmpty {
                self.showBanner(warnings.joined(separator: " "), kind: .warning)
            }

            async let searchOpened: Void = self.openSearchOnLaunch(generation: generation)
            // Absence from the registry alone never authorizes deletion.
            for id in self.pendingLibraryRemovals {
                guard !Task.isCancelled, self.monitoringGeneration == generation else { return }
                guard self.activeRemoveLibraryTasks[id] == nil, self.library(for: id) == nil,
                      self.persistence.hasPendingRemoval(id) else { continue }
                await self.finishLibraryRemoval(id)
            }
            guard !Task.isCancelled, self.monitoringGeneration == generation else { return }

            await self.refreshReviewInboxFromStore()
            guard !Task.isCancelled, self.monitoringGeneration == generation else { return }

            await monitoringReady.value
            guard !Task.isCancelled, self.monitoringGeneration == generation else { return }
            let activeLibraries = libsToMonitor.compactMap { self.library(for: $0.id) }
            let activeBaselines = self.libraryBaselines
            guard !activeLibraries.isEmpty else {
                await searchOpened
                return
            }
            _ = await self.changeMonitor.startMonitoringLibraries(activeLibraries, baselines: activeBaselines)
            if Task.isCancelled || self.monitoringGeneration != generation {
                for lib in activeLibraries {
                    await self.changeMonitor.stopMonitoring(libraryID: lib.id)
                }
                return
            }
            for lib in activeLibraries where self.library(for: lib.id) == nil {
                await self.changeMonitor.stopMonitoring(libraryID: lib.id)
            }
            await searchOpened
        }
    }

    private func openSearchOnLaunch(generation: UInt64) async {
        do {
            let needsRebuild = try await searchSession.openWorkspaceIndex(
                isCurrent: { self.monitoringGeneration == generation },
                membership: { (self.libraries, self.didLoadAuthoritativeStateOnLaunch ? self.persistence.registeredLibraries() : nil) }
            )
            guard !Task.isCancelled, monitoringGeneration == generation else { return }
            if needsRebuild { recoverSearchIndex() }
        } catch {
            guard !Task.isCancelled, monitoringGeneration == generation else { return }
            searchState = .error("Neon Ink couldn’t start search. \(error.localizedDescription)")
        }
    }

    private func restoreLaunchDocument() {
        if let currentDocumentID,
           library(for: currentDocumentID.libraryID) != nil {
            openDocument(currentDocumentID, recordHistory: false, userInitiated: false)
        } else if let libID = selectedSidebar.libraryID,
                  let lastDoc = library(for: libID)?.lastDocumentID {
            openDocument(lastDoc, recordHistory: false, userInitiated: false)
        }
    }

    public func shutdownMonitoring() {
        welcomeFlow.preparation?.cancel()
        flushReadingPositions()
        readingPositions.finishWriting()
        noteDrafts.flush()
        monitoringGeneration &+= 1
        cancelPendingOpen()
        pipeline.shutdown()
        // A committed removal must still purge the durable store during termination.
        if activeRemoveLibraryTasks.isEmpty {
            revisionOpenTask?.cancel()
            revisionOpenTask = nil
        }
        stopMCPReviewQueueMonitoring()
        restoreOnLaunchTask?.cancel()
        restoreOnLaunchTask = nil
        refreshReviewInboxTask?.cancel()
        refreshReviewInboxTask = nil
        isRefreshingReviewInbox = false
        lastMonitoringTask?.cancel()
        lastMonitoringTask = nil
        monitorEventsTask?.cancel()
        monitorEventsTask = nil
        monitoringReadyTask?.cancel()
        monitoringReadyTask = nil
        collectionResults.cancel()
        collectionResults.endRewrite()
        searchSession.cancelPendingQueries()
        for task in humanSaveRescanTasks.values {
            task.cancel()
        }
        humanSaveRescanTasks.removeAll()
        humanSavePendingDirtyPaths.removeAll()
        pendingEditorSaves.removeAll()
        for task in cleanReplacementResetTasks.values {
            task.cancel()
        }
        cleanReplacementResetTasks.removeAll()
        for task in blockedStopMonitoringTasks.values {
            task.cancel()
        }
        blockedStopMonitoringTasks.removeAll()
        recentChanges.cancelRefresh()
        let monitor = changeMonitor
        Task {
            await monitor.shutdown()
        }
    }

    /// Awaits all in-flight library removal cleanup tasks so termination does not drop
    /// durable review store or MCP review queue purges.
    public func flushPendingLibraryRemovalCleanup() async {
        while !activeRemoveLibraryTasks.isEmpty {
            let tasks = Array(activeRemoveLibraryTasks.values)
            for task in tasks {
                await task.value
            }
        }
    }

    @discardableResult
    func ensureMonitoringEventLoopStarted() -> Task<Void, Never> {
        if let monitoringReadyTask {
            return monitoringReadyTask
        }
        let monitor = changeMonitor
        let streamTask = Task<AsyncStream<LibraryChangeUpdate>, Never> {
            await monitor.updates()
        }
        let generation = monitoringGeneration
        let readyTask = Task<Void, Never> { [weak self] in
            await withTaskCancellationHandler {
                _ = await streamTask.value
                guard let self, !Task.isCancelled, self.monitoringGeneration == generation else { return }
                await self.captureMissingLibraryRootIdentitiesInMemoryAsync(generation: generation)
                await self.restoreCheckpoints(generation: generation)
            } onCancel: {
                streamTask.cancel()
            }
        }
        monitoringReadyTask = readyTask
        monitorEventsTask = Task { [weak self] in
            let stream = await streamTask.value
            await readyTask.value
            guard !Task.isCancelled else { return }
            for await event in stream {
                guard !Task.isCancelled, let self else { break }
                await self.handleLibraryChangeEvent(event)
            }
        }
        return readyTask
    }

    private func handleLibraryChangeEvent(_ update: LibraryChangeUpdate) async {
        let event = update.change
        if case .stopped(let id) = event {
            if await !changeMonitor.isMonitoring(libraryID: id) { scanningLibraryIDs.remove(id) }
            return
        }
        guard let targetLibrary = library(for: update.libraryID), update.matches(targetLibrary) else { return }
        if let snapshot = event.snapshot {
            await applySuccessfulSnapshot(
                snapshot,
                reconciliation: event.reconciliation,
                isInitialBaseline: event.reconciliation == nil,
                monitorUpdate: update
            )
        } else if case .unavailable(let libraryID, let error) = event {
            guard await changeMonitor.unavailableError(for: libraryID) == error, update.isCurrentSession else { return }
            switch error {
            case .folderUnavailable, .notADirectory:
                // A mismatched directory never reaches snapshot publication. Apply the
                // same root guard here before resetting state or authorizing a fresh scan.
                await revisionOpenTask?.value
                guard update.isCurrentSession, let live = library(for: libraryID), update.matches(live),
                      case .allowed(didReplaceRoot: false) = await applyRootGuardAsync(
                          for: libraryID, context: .automaticSnapshot, showMissingBanner: false
                      ), update.isCurrentSession else { return }
            case .unreadable, .cancelled:
                break
            }
            scanningLibraryIDs.remove(libraryID)
            offlineLibraryIDs.insert(libraryID)
            invalidateOfflineLibrary(libraryID)
            // Never treat an unavailable library as empty: keep persisted `libraryBaselines[libraryID]`
            // intact and record disconnection in `ReviewInboxStore`.
            if let reviewInboxStore {
                do {
                    try await reviewInboxStore.markLibraryDisconnected(
                        libraryID: libraryID,
                        reason: error.localizedDescription
                    )
                } catch {
                    CrashReporting.record(error, operation: "review_store.mark_disconnected")
                    reviewStoreErrorMessage = "Neon Ink couldn’t remember that “\(targetLibrary.displayName)” is offline. \(error.localizedDescription)"
                    showBanner(reviewStoreErrorMessage!, kind: .warning)
                }
            }
            await refreshReviewInboxFromStore()
            // Re-run active search / backlinks so disconnected library results never leak.
            refreshAfterLibraryWentOffline(libraryID)
        }
    }

    /// Single notification hook when a library's availability, contents, exclusions, or
    /// registration changes so feature controllers subscribe in one place.
    func libraryStateDidChange(_ libraryID: UUID) {
        sourceEditor.libraryDidChange(libraryID)
    }

    /// Unloads any active document belonging to `libraryID` without clearing `currentDocumentID`,
    /// `lastDocumentPath`, or reading positions.
    func resetLoadedDocumentPipelinePreservingSelection(for libraryID: UUID) {
        pendingEditorSaves = pendingEditorSaves.filter { $0.key.libraryID != libraryID }
        guard loadedDocument?.id.libraryID == libraryID
            || (isLoadingDocument && currentDocumentID?.libraryID == libraryID) else {
            return
        }
        // Keep the latest mode through a missing drive or a reconnect at a
        // different path. A previous history entry may describe an older mode.
        if let id = currentDocumentID, let mode = currentMarkdownMode {
            resumeDestination = NavigationEntry(documentID: id, anchor: nil, mode: mode)
            navigationDestination = nil
        }
        flushReadingPositions(leavingDocument: true)
        sourceEditor.documentWillChange()
        documentReview.reset()
        pipeline.reset()
        dismissedChangeRevision = nil
        currentDocumentReviewState = nil
        currentDocumentComparison = nil
        isDocumentChangesPresented = false
        activeHeadingID = nil
        presentationState.reset()
        find.clearMatches()
    }

    func applySuccessfulSnapshot(
        _ snapshot: LibrarySnapshot,
        reconciliation: LibraryReconciliation?,
        isInitialBaseline: Bool,
        monitorUpdate: LibraryChangeUpdate? = nil
    ) async {
        let generation = monitoringGeneration
        let libraryID = snapshot.libraryID
        var remainingChanges: (changes: LibraryReconciliation, prior: LibraryBaseline)?
        await snapshots.apply(
            snapshot, reconciliation: reconciliation, isInitialBaseline: isInitialBaseline, includeReview: reviewInboxStore != nil,
            monitorUpdate: monitorUpdate, savedBaseline: { self.libraryBaselines[libraryID] },
            registration: { [self] in
                guard monitoringGeneration == generation, let library = library(for: libraryID) else { return nil }
                return .init(library: library, offline: offlineLibraryIDs.contains(libraryID),
                             blocked: blockedMismatchedRootByLibrary[libraryID] != nil, reset: cleanReplacementResetState[libraryID])
            },
            awaitPrerequisites: {
                await revisionOpenTask?.value
                // A folder move must register the open note's receipt before an early FSEvent is applied.
                if let pendingMove, pendingMove.libraryID == libraryID { _ = await pendingMove.task.result }
            },
            resolvedSnapshot: { snapshot in
                if recoveringMoves.contains(libraryID), let receipt = workspaceMoves[libraryID], let baseline = libraryBaselines[libraryID] {
                    remainingChanges = await receipt.remainingChanges(from: baseline, to: snapshot)
                }
            },
            authorize: {
                await applyRootGuardAsync(for: libraryID, context: .automaticSnapshot, restartMonitorOnCleanReplacement: false,
                                          showMissingBanner: false, scannedRootIdentity: snapshot.scannedRootIdentity)
            },
            awaitReset: { await cleanReplacementResetTasks[libraryID]?.value },
            catalog: {
                .init(items: documentsByLibrary[libraryID], tree: folderTreesByLibrary[libraryID],
                      baseline: reviewNeedsFullSync.contains(libraryID) ? nil : libraryBaselines[libraryID])
            },
            publish: { publication in
                let snapshot = publication.snapshot
                // A rejected delivery must not change the index's refresh scope.
                if let monitorUpdate {
                    if case .coldStart = monitorUpdate.change { pendingFullSearchResyncLibraryIDs.insert(libraryID) }
                    if monitorUpdate.isRecovery { pendingFullSearchResyncLibraryIDs.insert(libraryID) }
                }
                let canPatch = needsFullCheckpoint.insert(libraryID).inserted
                let prior = publication.projection.replacementIDs == nil ? libraryBaselines[libraryID] : nil
                let observed = publication.cleanReplacement ? nil : remainingChanges?.changes ?? publication.reconciliation
                let moves = observed?.renamed ?? [:]
                let moveID = moves.isEmpty ? nil : UUID()
                recoveringMoves.remove(libraryID)
                if publication.cleanReplacement { forgetCheckpoint(libraryID) }
                if !moves.isEmpty {
                    workspaceMoves[libraryID, default: WorkspaceMoveReceipt(generation: checkpointGenerations[libraryID], root: publication.library.rootIdentity)].record(moves)
                }
                let favoritesChanged = publishCatalog(publication, moves: moves)
                // A restored collection can use its existing index as soon as
                // discovery verifies this folder, even if the next sync fails.
                // A replacement folder must wait for its own index.
                if !publication.cleanReplacement, collectionResults.awaitingCatalog.contains(libraryID) {
                    refreshCollection()
                }
                let namingOpenNote = newNoteTitle?.submitting == true && newNoteTitle?.id == currentDocumentID
                let positionMoves = moves
                if !positionMoves.isEmpty {
                    if let currentDocumentID, moves[currentDocumentID] != nil { flushReadingPositions() }
                    readingPositions.beginMove(positionMoves, in: libraryID, operationID: moveID)
                }
                let observedAt = Date()
                if let moveID, let observed {
                    // Quit can save the registry and positions synchronously before
                    // the first Inbox await returns. Give them the same operation.
                    workspaceMoves[libraryID]?.deferChanges(
                        observed, in: snapshot, previous: remainingChanges?.prior ?? prior,
                        activeExclusions: publication.library.exclusions, operation: moveID, at: observedAt
                    )
                }
                let activeDocumentRenamedTo = applySnapshotRenames(moves, in: snapshot)
                if publication.projection.replacementIDs == nil {
                    scheduleSave()
                    refreshMCPAccessState()
                } else if favoritesChanged {
                    scheduleSave()
                }
                return (naming: namingOpenNote, renamedTo: activeDocumentRenamedTo, prior: remainingChanges?.prior ?? prior, canPatch: canPatch && remainingChanges == nil,
                        positionMoves: positionMoves, operation: moveID, stagedAt: observedAt, observed: observed)
            },
            reconcile: { publication, reader, currentRoot in
                let snapshot = publication.snapshot
                // Clear the marker only after the Inbox accepted this generation.
                // An interrupted turn must also recover before applying another patch.
                reviewNeedsFullSync.insert(libraryID)
                var reviewSucceeded = false
                var hasReviewReceipt = false
                var inboxUpdates = publication.projection.replacementIDs
                var indexScheduled = false
                defer {
                    if !reviewSucceeded, let changes = reader.observed,
                       !changes.modified.isEmpty || !changes.renamed.isEmpty || !changes.added.isEmpty || !changes.removed.isEmpty,
                       let live = library(for: libraryID), live.pendingReviewReset == nil,
                       let root = publication.library.rootIdentity, live.rootIdentity?.matches(root) == true {
                        // Publication already exposed this change. Preserve the
                        // observation even if cancellation preempted the Inbox.
                        let count = workspaceMoves[libraryID]?.deferred.count ?? 0
                        workspaceMoves[libraryID, default: WorkspaceMoveReceipt(generation: checkpointGenerations[libraryID], root: root)]
                            .deferChanges(changes, in: snapshot, previous: reader.prior, activeExclusions: publication.library.exclusions,
                                          operation: reader.operation, at: reader.stagedAt)
                        if let receipts = workspaceMoves[libraryID]?.deferred, receipts.count > count || reader.operation != nil {
                            readingPositions.setDeferred(receipts, in: libraryID)
                            saveImmediately()
                        }
                    }
                    if !reader.positionMoves.isEmpty { readingPositions.endMove(in: libraryID) }
                    // Publication already advanced the catalog. A cancelled
                    // turn may still owe the index the edits in this scan.
                    if !indexScheduled, library(for: libraryID) != nil {
                        pendingFullSearchResyncLibraryIDs.insert(libraryID)
                    }
                }
                await publication.synchronize(
                    currentRoot: currentRoot,
                    review: {
                        let result = await reconcileSnapshotReview(publication, observed: reader.observed, previous: reader.prior,
                                                                   operation: reader.operation, currentRoot: currentRoot)
                        reviewSucceeded = result != nil
                        if let summary = result?.summary, summary.renameOperationID != nil, currentRoot() != nil {
                            hasReviewReceipt = true
                            if reader.operation != nil { workspaceMoves[libraryID]?.didStageDeferredMoves() }
                            if !summary.renamedDocuments.isEmpty || !summary.addedDocuments.isEmpty || !summary.deletedDocuments.isEmpty {
                                workspaceMoves[libraryID, default: WorkspaceMoveReceipt(generation: checkpointGenerations[libraryID], root: publication.library.rootIdentity)]
                                    .protectReviewPaths(in: [summary])
                            }
                        }
                        if result?.incremental != true { inboxUpdates = nil }
                        return result?.summary
                    },
                    annotations: { summary in
                        // Never replay a monitor rename without a receipt after an Inbox write failed.
                        if summary == nil, let open = sourceEditor.session.documentID, reader.positionMoves[open] != nil {
                            // Keep the editor's fallback from moving drafts without an operation ID.
                            sourceEditor.documentWillChange()
                            showBanner("Editing paused after the file moved. Neon Ink will check for the recovery copy when Inbox is available.", kind: .warning)
                        }
                        if summary == nil, reader.operation != nil {
                            readingPositions.holdChanges(reader.positionMoves, in: libraryID)
                        }
                        return await reconcileM4Stores(for: snapshot, reconciliation: reader.observed, reviewSummary: summary, previous: reader.prior,
                                                       isInitialBaseline: publication.isInitialBaseline, activeExclusions: publication.library.exclusions,
                                                       isCurrent: { currentRoot() != nil })
                    },
                    notifyChange: {
                        if let ids = publication.projection.replacementIDs,
                           !sourceEditor.isOpening, ![currentDocumentID, sourceEditor.session.documentID].compactMap({ $0 }).contains(where: ids.contains) {
                            return
                        }
                        libraryStateDidChange(libraryID)
                    },
                    consumeRequests: {
                        mcpRescanScheduledLibraryIDs.remove(libraryID)
                        if await consumePendingMCPReviewRequests(forLibraryID: libraryID) { inboxUpdates = nil }
                    },
                    acknowledgeSaves: {
                        if !pendingEditorSaves.isEmpty { await acknowledgeEditorSaves(in: snapshot, matching: inboxUpdates) }
                    },
                    replayRead: {
                        guard reviewSucceeded, let id = inboxReads.deferred?.documentID, inboxUpdates?.contains(id) != false else { return }
                        await replayDeferredReadReceipt(in: snapshot)
                    },
                    index: { library in
                        scheduleSearchSync(for: library, snapshot: snapshot, reconciliation: publication.reconciliation,
                                           initialBaseline: publication.isInitialBaseline, replacements: publication.projection.replacements)
                        indexScheduled = true
                    },
                    refreshInbox: {
                        if await inbox.refresh(libraries: { libraries }, offlineIDs: { offlineLibraryIDs }, affected: inboxUpdates) {
                            inboxUpdates = inbox.lastRefreshIDs
                            // A read can also evict a comparison in the active library.
                            if let id = currentDocumentID, id.libraryID != libraryID, inboxUpdates?.contains(id) != false {
                                await refreshCurrentDocumentReviewState(for: id)
                            }
                        }
                        inbox.awaitingInitialScan.remove(libraryID)
                    },
                    activeDocument: {
                        guard let id = currentDocumentID, inboxUpdates?.contains(id) != false else { return nil }
                        return id
                    },
                    refreshReview: { await refreshCurrentDocumentReviewState(for: $0) },
                    updateReader: { id, mutated in
                        await updateSnapshotReader(publication, activeDocID: id, activeDocumentRenamedTo: reader.renamedTo,
                                                   namingOpenNote: reader.naming, didMutateM4Stores: mutated)
                    }
                )
                guard reviewSucceeded, let library = currentRoot(), library.exclusions == publication.library.exclusions else { return }
                if hasReviewReceipt || workspaceMoves[libraryID]?.hasHandoff == true {
                    let pending = await reviewInboxStore?.pendingRenames(for: libraryID) ?? []
                    guard currentRoot() != nil else { return }
                    workspaceMoves[libraryID]?.refreshReviewPaths(pending)
                }
                reviewNeedsFullSync.remove(libraryID)
                await commitCheckpoint(for: library, previous: reader.canPatch ? reader.prior : nil,
                                       replacements: reader.canPatch ? publication.projection.replacementIDs : nil, currentRoot: currentRoot)
            },
            finish: { finishItemFeedback(libraryID) }
        )
    }

    private func publishCatalog(_ publication: LibrarySnapshotPublication, moves: [DocumentID: DocumentID]) -> Bool {
        let snapshot = publication.snapshot
        let libraryID = snapshot.libraryID
        let projection = publication.projection
        cleanReplacementResetState[libraryID] = nil
        scanningLibraryIDs.remove(libraryID)
        // A rebuild may have skipped this library even if the scanner sees no changes.
        if offlineLibraryIDs.remove(libraryID) != nil {
            pendingFullSearchResyncLibraryIDs.insert(libraryID)
        }
        if !publication.cleanReplacement {
            followSavedDestinations(in: snapshot, library: publication.library)
        }
        let favoritesChanged = reconcileFavorites(snapshot, library: publication.library,
                                                  renamed: moves,
                                                  replacementIDs: projection.replacementIDs)
        if favoritesChanged || projection.replacementIDs?.contains(where: { favorites[$0] != nil }) != false {
            favoriteSnapshotRevision &+= 1
        }
        libraryBaselines[libraryID] = projection.baseline
        if let replacements = projection.replacements {
            // Paths and availability are unchanged. Preserve the folder tree,
            // disambiguation labels, wiki path index and collection scope.
            if !replacements.previousItems.isEmpty {
                catalogItems[libraryID] = projection.items
                documentCatalogRevision &+= 1
            }
            if !replacements.previousItems.isEmpty || publication.reconciliation?.modified.isEmpty == false {
                libraryCatalogRevisions[libraryID, default: 0] &+= 1
            }
            recentChanges.replace(replacements, in: snapshot)
            return favoritesChanged
        }
        let items = projection.items
        documentsByLibrary[libraryID] = items
        if let tree = projection.replacementTree {
            folderTreesByLibrary[libraryID] = tree
        } else if folderTreesByLibrary[libraryID] == nil {
            // A temporary block can clear the cache before the same root is verified again.
            folderTreesByLibrary[libraryID] = publication.previousTree
        }
        if case .folder(libraryID, let path) = selectedSidebar,
           publication.previousFolders?.contains(path) != false, !snapshot.folders.contains(path),
           !items.contains(where: { LibraryFileSystem.pathSuffix($0.relativePath, afterFolderPrefix: path + "/") != nil }) {
            reconcileSidebar(.library(libraryID))
        }
        invalidateRecentlyChangedItems(purgeStaleCache: false)

        return favoritesChanged
    }

    func reconcileSnapshotReview(
        _ publication: LibrarySnapshotPublication, observed: LibraryReconciliation?, previous: LibraryBaseline?, operation: UUID?,
        currentRoot: @MainActor () -> LibraryRecord?
    ) async -> (summary: ReviewReconcileSummary, incremental: Bool)? {
        guard let reviewInboxStore else { return nil }
        let libraryID = publication.library.id
        let snapshot = publication.snapshot
        let changes = publication.projection.replacements?.reviewChanges
        do {
            // A crash after the Inbox commit must leave enough evidence to
            // distinguish this move from another publication of the same paths.
            if operation != nil { try persistCurrentState() }
            if let held = workspaceMoves[libraryID]?.earlierChanges(before: operation), !held.isEmpty {
                try await reviewInboxStore.stageDeferredChanges(held, in: libraryID)
                guard currentRoot() != nil else { return nil }
                workspaceMoves[libraryID]?.didStageDeferredMoves(except: operation)
            }
            var blockedRename = false
            while let pending = await reviewInboxStore.pendingRename(for: libraryID) {
                _ = await reconcileM4Stores(for: snapshot, reconciliation: nil, reviewSummary: pending,
                                            isInitialBaseline: false, activeExclusions: publication.library.exclusions, recovering: true,
                                            isCurrent: { currentRoot() != nil })
                if await reviewInboxStore.pendingRename(for: libraryID)?.renameOperationID == pending.renameOperationID {
                    blockedRename = true
                    break
                }
            }
            guard currentRoot() != nil else { return nil }
            if !blockedRename, let changes {
                do {
                    let summary = try await reviewInboxStore.reconcileChanges(changes)
                    return (summary, true)
                } catch ReviewStoreError.requiresFullReconciliation {
                    // Unknown or disconnected records must recover from a full inventory.
                }
            }
            let prepared = await publication.projection.completeReview(for: snapshot, reconciliation: publication.reconciliation)
            guard currentRoot() != nil else { return nil }
            let complete = prepared.snapshot(cleanReplacement: publication.cleanReplacement,
                                             activeExclusions: publication.library.exclusions,
                                             remainingRenames: observed?.renamed)
            // Establish a first draft before the operation's reuse cutoff.
            if let id = sourceEditor.session.documentID, complete.renames[id] != nil {
                _ = await sourceEditor.session.flushDraft()
                guard currentRoot() != nil else { return nil }
            }
            var surviving: [DocumentID: RevisionReviewStore.ReconciliationMetadata]?
            if !blockedRename, await reviewInboxStore.needsAuthorityRecovery(for: libraryID) {
                surviving = await revisionReviewStore?.reconciliationMetadata(in: libraryID)
            }
            guard currentRoot() != nil else { return nil }
            let summary = try await reviewInboxStore.reconcile(complete, stageRenames: true, initialChanges: observed,
                                                               previous: previous, operation: operation, surviving: surviving)
            if currentRoot() != nil, reviewStoreErrorMessage != nil { reviewStoreErrorMessage = nil }
            return (summary, false)
        } catch {
            guard currentRoot() != nil else { return nil }
            CrashReporting.record(error, operation: "review_store.reconcile")
            let message = "Could not update Inbox state: \(error.localizedDescription)"
            reviewStoreErrorMessage = message
            showBanner(message, kind: .warning)
            return nil
        }
    }

    private func updateSnapshotReader(
        _ publication: LibrarySnapshotPublication, activeDocID: DocumentID, activeDocumentRenamedTo: DocumentID?,
        namingOpenNote: Bool, didMutateM4Stores: Bool
    ) async {
        let snapshot = publication.snapshot
        let renamed = activeDocumentRenamedTo == activeDocID
        let update = SnapshotReaderUpdate(
            id: activeDocID, reconciliation: publication.reconciliation, isInitialBaseline: publication.isInitialBaseline,
            renamed: renamed, namingOpenNote: namingOpenNote, awaitingContent: snapshot.isAwaitingContent(activeDocID),
            expectedRevision: snapshot.documents[activeDocID]?.revision, currentRevision: currentDocumentRevision,
            loaded: loadedDocument
        )
        if publication.wasOffline, loadedDocument == nil, !isLoadingDocument, snapshot.documents[activeDocID] != nil {
            // The same folder came back in place. Finish opening the note that was waiting for it
            // without moving the sidebar. In Inbox, that flag would also force Read mode.
            openDocument(activeDocID, recordHistory: false, keepMiddlePane: !isReviewInboxSelected, userInitiated: false)
        } else if update.reload {
            reloadCurrentDocumentPreservingAnchor(for: activeDocID, skipEntryRootGuard: true)
        } else if renamed, loadedDocument == nil {
            // No replacement load will finish the pending view for a cloud-only rename.
            pipeline.isLoading = false
        }
        if let banner = update.banner {
            showBanner(banner.message, kind: banner.kind)
        }
        if !update.reload, renamed || (didMutateM4Stores && reviewInboxStore == nil) {
            await documentReview.refresh()
        }
    }

    private func applySnapshotRenames(_ renamed: [DocumentID: DocumentID], in snapshot: LibrarySnapshot) -> DocumentID? {
        guard !renamed.isEmpty, let libIndex = libraries.firstIndex(where: { $0.id == snapshot.libraryID }) else { return nil }
        let libraryID = snapshot.libraryID
        let carryover = LibraryRenameAnchorCarryover.carryOver(
            documentFolds: libraries[libIndex].documentFolds,
            lastDocumentPath: libraries[libIndex].lastDocumentPath,
            renamed: renamed,
            libraryID: libraryID
        )
        if carryover.changed {
            libraries[libIndex].documentFolds = carryover.documentFolds
            libraries[libIndex].lastDocumentPath = carryover.lastDocumentPath
        }

        history.remap(renamed)
        welcomeFlow.tour?.origin.entry?.remap(renamed)
        reviewDraftSession.draftStore.remap(renamed)

        guard let move = SnapshotDocumentRename(currentDocumentID, renamed: renamed, in: snapshot) else { return nil }
        let retained = collectionResults.retained == move.source
        let finished = collectionResults.finished == move.source
        // The old text view stays interactive until the replacement load arrives.
        if displayedReadingDocument == move.source { renamedReadingDocument = move.target }
        themes.readingSession?.documentID = move.target
        currentDocumentID = move.target
        if retained { collectionResults.moveRetainedRow(from: move.source, to: move.target) }
        if finished { collectionResults.finished = move.target }
        if let receipt = deferredReadReceipt, receipt.documentID == move.source {
            deferredReadReceipt = move.remap(receipt)
        }
        if let comparison = loadedDocumentComparison, comparison.documentID == move.source {
            currentDocumentComparison = move.remap(comparison)
        }
        return move.target
    }

    private func replayDeferredReadReceipt(in snapshot: LibrarySnapshot) async {
        guard let id = currentDocumentID, id.libraryID == snapshot.libraryID else { return }
        await inboxReads.replay(in: reviewInboxStore, token: activeLoadToken, id: id, revision: currentDocumentRevision,
                                scannedRevision: snapshot.documents[id]?.revision,
                                rescan: { [weak self] in await self?.rescanForInbox($0) }, onError: reportReadError)
    }

    var currentMarkdownMode: MarkdownWorkspaceMode? {
        guard let id = currentDocumentID else { return nil }
        guard let loadedDocument else {
            let destination = navigationDestination ?? resumeDestination
            return destination?.documentID == id ? destination?.mode : nil
        }
        guard loadedDocument.id == id, loadedDocument.format == .markdown else { return nil }
        if !sourceEditor.isEditing, pendingLivePreviewID == id {
            return navigationDestination?.mode ?? .live
        }
        // A temporary reading setup must not become the note's saved mode.
        if !sourceEditor.isEditing, let session = themes.readingSession { return session.usualMode }
        return sourceEditor.resumeMode
    }

    func commitSavedSearches(_ next: [SavedSearch], renamingTags replaced: [DocumentID: RewrittenNote]? = nil) throws {
        let previous = activeCollection
        let removing = previous.map { search in !next.contains { $0.id == search.id } } ?? false
        try persistStateSnapshot(libraries: libraries, selectedSidebar: removing ? .allLibraries : selectedSidebar, currentDocument: currentDocumentID,
                                 collections: next)
        savedSearches = next
        if removing { reconcileSidebar(.allLibraries) }
        else if let previous, let current = activeCollection,
                previous.scope != current.scope || previous.reading != current.reading ||
                !previous.query.utf8.elementsEqual(current.query.utf8) {
            if previous.scope == current.scope, previous.query.utf8.elementsEqual(current.query.utf8),
               collectionResults.phase == .ready {
                // Only private filters changed. Keep the index answer, including
                // any in-flight refresh, but start over with no retained row.
                collectionResults.retained = nil
                collectionResults.finished = nil
                return
            }
            // A tag rename asks for the same notes by another name. Keep the open
            // row and the list until the index has read the rewritten notes.
            if let replaced {
                collectionResults.awaitRewrite(replaced, scan: lastMonitoringTask) { [weak self] in self?.refreshCollection() }
            }
            refreshCollection(reset: replaced == nil)
        }
    }

    func persistStateSnapshot(
        libraries: [LibraryRecord],
        selectedSidebar: SidebarSelection,
        currentDocument: DocumentID?,
        collections: [SavedSearch]? = nil
    ) throws {
        if collections == nil { persistTask?.cancel() }
        if let workspaceError { throw workspaceError }
        // Quitting during a lesson should resume the person's own library.
        let origin = welcomeFlow.tour?.origin
        let destination = origin.map { tourDestination($0, libraries: libraries, collections: collections ?? savedSearches) }
        var snapshot = AppStateSnapshot(
            libraries: libraries,
            selectedSidebar: destination?.sidebar ?? selectedSidebar,
            currentDocument: destination == nil ? currentDocument : destination?.document,
            pinnedInspector: pinnedInspector?.rawValue,
            appearance: appearance,
            welcomeCompleted: welcomeFlow.isComplete,
            lastSeenAppVersion: whatsNewUpgradeState.lastSeenAppVersion,
            pendingWhatsNewVersion: whatsNewUpgradeState.pendingWhatsNewVersion
        )
        snapshot.sampleCopy = welcomeFlow.sampleCopy
        snapshot.savedSearches = collections ?? savedSearches
        snapshot.pendingLibraryRemovals = pendingLibraryRemovals
        snapshot.workspaceMoves = workspaceMoves.filter { id, receipt in
            libraries.contains { $0.id == id && receipt.belongs(to: $0) }
        }
        if let destination, destination.document == nil, let id = destination.sidebar.libraryID,
           let index = snapshot.libraries.firstIndex(where: { $0.id == id && $0.id == origin?.libraryID }) {
            // Launch also tries the selected library's last note when no document is saved.
            snapshot.libraries[index].lastDocumentPath = nil
        }
        if destination?.document != nil, let entry = origin?.entry {
            snapshot.currentMarkdownMode = entry.mode?.rawValue
        } else if snapshot.currentDocument == currentDocumentID {
            snapshot.currentMarkdownMode = currentMarkdownMode?.rawValue
        }
        for (id, favorite) in favorites where libraries.first(where: { $0.id == id.libraryID })?.rootIdentity?.matches(favorite.root) == true {
            snapshot.favorites[id] = favorite.afterSaves(in: id.libraryID)
        }
        try persistence.save(snapshot)
        publishSharedCatalogIfChanged(libraries)
    }

    func persistCurrentState() throws {
        try persistStateSnapshot(
            libraries: libraries,
            selectedSidebar: selectedSidebar,
            currentDocument: currentDocumentID
        )
    }

    public func saveImmediately() {
        noteDrafts.flush()
        flushReadingPositions()
        do {
            try persistCurrentState()
        } catch {
            showBanner("Could not save app state: \(error.localizedDescription)", kind: .warning)
        }
    }

    func scheduleSave() {
        persistTask?.cancel()
        persistTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            self.saveImmediately()
        }
    }

    // MARK: - Full-Text Search, Backlinks & Index Recovery

    private func configureSearchSessionCallbacks() {
        searchSession.onRebuildingStateChange = { [weak self] isRebuilding in
            self?.isRebuildingSearchIndex = isRebuilding
            self?.refreshCollection()
            if !isRebuilding, let self {
                tagInventoryRevision &+= 1
                searchIndexRevision &+= 1
                for library in libraries {
                    libraryIndexRevisions[library.id, default: .init()].record(
                        .init(content: true, dates: true, tags: true, aliases: true), at: searchIndexRevision
                    )
                }
            }
        }
        searchSession.onSearchStateChange = { [weak self] state in
            self?.searchState = state
        }
        searchSession.onSearchTotalChange = { [weak self] total in
            self?.searchTotal = total
        }
        searchSession.onBacklinksStateChange = { [weak self] state in
            self?.backlinksState = state
        }
        searchSession.onBanner = { [weak self] message, isWarning in
            self?.showBanner(message, kind: isWarning ? .warning : .info)
        }
        searchSession.onCorruptionDetected = { [weak self] in
            self?.recoverSearchIndex()
        }
    }

    public func selectSearch(scope: FullTextSearchScope? = nil) {
        if middlePane != .search {
            searchOrigin = middlePane
            selectTransferredQuery = false
            searchScope = scope ?? launchScope
        } else if let scope {
            searchScope = scope
        }
        middlePane = .search
        if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            executeSearchNow()
        } else {
            searchSession.setIdleIfNotRebuilding()
        }
    }

    public func updateSearchQuery(_ newQuery: String) {
        searchQuery = newQuery
        searchSession.scheduleSearch(query: newQuery) { [weak self] in
            self?.executeSearchNow()
        }
    }

    public func updateSearchScope(_ newScope: FullTextSearchScope) {
        searchScope = newScope
        if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            executeSearchNow()
        }
    }

    public func executeSearchNow() {
        searchSession.executeSearch(
            query: searchQuery,
            scope: searchScope,
            libraries: personalLibraries,
            offlineLibraryIDs: offlineLibraryIDs,
            modifiedDatesByDocumentID: [:],
            modifiedAt: { [weak self] id in
                guard let self else { return nil }
                if let snapshot = latestSnapshotsByLibrary[id.libraryID] {
                    return snapshot.documents[id]?.item.modifiedAt
                }
                return documentsByLibrary[id.libraryID]?.first { $0.id == id }?.modifiedAt
            }
        )
    }

    public func openSearchResult(_ item: SearchResultRowItem) {
        openDocument(
            item.documentID,
            recordHistory: true,
            targetSlug: item.matchedHeadingSlug,
            keepMiddlePane: true,
            passage: item
        )
    }

    private func revealSearchDestination(in rendered: RenderedMarkdownDocument) {
        let range: NSRange
        let backlink = navigationDestination?.backlink
        if let occurrence = backlink {
            navigationDestination?.backlink = nil
            guard navigationDestination?.documentID == currentDocumentID,
                  let match = rendered.backlinkRange(occurrence, revision: currentDocumentRevision) else { return }
            range = match
        } else {
            guard let destination = searchDestination, destination.documentID == currentDocumentID else { return }
            searchDestination = nil
            let slug = destination.matchedHeadingSlug.map { loadedDocument?.readerSlug(indexed: $0, title: destination.matchedHeading) ?? $0 }
            let start = rendered.headings.first { $0.outline.slug == slug }?.range.location ?? 0
            let text = rendered.attributedString.string as NSString
            guard let match = SearchPassage.match(destination, in: text, from: start) else { return }
            range = match
        }
        find.highlight(range, backlink: backlink != nil)
        seedNavigationAnchor(at: range.location, in: rendered)
        pendingScrollTarget = .range(range)
        scrollRequestRevision &+= 1
    }

    /// A scroller can change the width before TextKit reports the first
    /// visible line. Seed that reflow once, then let scrolling replace it.
    private func seedNavigationAnchor(at offset: Int, in rendered: RenderedMarkdownDocument) {
        readingPositionUnresolved = false
        let fraction = Double(offset) / Double(max(1, rendered.attributedString.length))
        currentLiveAnchor = rendered.makeReadingAnchor(atCharacterOffset: offset, scrollFraction: fraction)
    }

    public func refreshBacklinksForCurrentDocument() {
        searchSession.refreshBacklinks(
            for: currentDocumentID,
            libraries: browsingLibraries,
            offlineLibraryIDs: offlineLibraryIDs,
            currentDocumentProvider: { [weak self] in self?.currentDocumentID }
        )
    }

    public func openBacklink(_ item: BacklinkRowItem) {
        openDocument(
            item.sourceDocumentID,
            recordHistory: true,
            targetSlug: item.sourceHeadingSlug,
            keepMiddlePane: true,
            navigation: NavigationEntry(documentID: item.sourceDocumentID, anchor: nil, mode: .read, backlink: item.occurrence)
        )
    }

    private func scheduleSearchSync(
        for library: LibraryRecord,
        snapshot: LibrarySnapshot,
        reconciliation: LibraryReconciliation?,
        initialBaseline: Bool,
        replacements: LibrarySnapshotProjection.Replacements?
    ) {
        let libraryID = library.id
        let updates = pendingIndexUpdates[libraryID] ?? LibraryIndexUpdates()
        pendingIndexUpdates[libraryID] = updates
        let confirmReplacement: (@Sendable () async -> Void)?
        if library.pendingCollectionIndex != nil {
            pendingFullSearchResyncLibraryIDs.insert(libraryID)
            confirmReplacement = { [weak self, generation = monitoringGeneration] in
                await self?.confirmCollectionIndex(for: library, generation: generation)
            }
        } else {
            confirmReplacement = nil
        }
        let previous = pendingFullSearchResyncLibraryIDs.contains(libraryID) ? nil : replacements?.previousRevisions
        let datesChanged = replacements?.previousItems.contains {
            snapshot.documents[$0.key]?.item.modifiedAt != $0.value.modifiedAt
        } == true
        let present: @MainActor () -> Bool = { [weak self] in
            guard let self, let current = self.library(for: libraryID) else { return false }
            return current.rootIdentity == library.rootIdentity && current.rootPath == library.rootPath &&
                current.exclusions == library.exclusions && !offlineLibraryIDs.contains(libraryID)
        }
        let queued: SearchIndexCoordinator.QueuedSyncCompletion = { @MainActor [weak self, generation = monitoringGeneration] needsPublication in
            await confirmReplacement?()
            // Recovery can commit edits from an earlier publication, including
            // changes to notes outside this update's before/after comparison.
            guard needsPublication, let self, monitoringGeneration == generation, present() else { return }
            publishSearchChanges(.all, in: libraryID)
        }
        let sync = updates.schedule(
            searchCoordinator, previousRevisions: previous, contentChanged: reconciliation?.modified.isEmpty == false, datesChanged: datesChanged,
            enqueue: { [weak self] onSynced in
                guard let self, present() else { return nil }
                return searchSession.indexSnapshot(
                    for: library, snapshot: snapshot, reconciliation: reconciliation, initialBaseline: initialBaseline,
                    onQueuedSyncCompleted: queued,
                    pendingFullSync: &pendingFullSearchResyncLibraryIDs, isLibraryPresent: present, onSynced: onSynced
                )
            },
            publish: { [weak self, weak updates] changes, failed in
                guard let self, pendingIndexUpdates[libraryID] === updates else { return }
                pendingIndexUpdates[libraryID] = nil
                guard present() else {
                    if self.library(for: libraryID) != nil { pendingFullSearchResyncLibraryIDs.insert(libraryID) }
                    return
                }
                if failed { pendingFullSearchResyncLibraryIDs.insert(libraryID) }
                publishSearchChanges(changes, in: libraryID)
            }
        )
        guard let confirmReplacement else {
            lastSearchSyncTask = sync
            return
        }
        lastSearchSyncTask = Task {
            await sync.value
            await confirmReplacement()
        }
    }

    private func publishSearchChanges(_ changes: LibraryIndexUpdates.Changes, in libraryID: UUID) {
        if changes.hasChanges {
            searchIndexRevision &+= 1
            libraryIndexRevisions[libraryID, default: .init()].record(changes, at: searchIndexRevision)
        }
        if changes.tags { tagInventoryRevision &+= 1 }
        if let search = activeCollection, search.needsIndex, search.scope.libraryID == nil || search.scope.libraryID == libraryID,
           changes.affects(DocumentSearchQuery(parsing: search.query)) || collectionResults.phase != .ready ||
           !collectionResults.rewritten.isEmpty {
            refreshCollection()
        }
        if changes.hasChanges, isSearchSelected, searchScope.libraryID == nil || searchScope.libraryID == libraryID,
           !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            executeSearchNow()
        }
        if changes.links || changes.aliases, currentDocumentID?.libraryID == libraryID {
            refreshBacklinksForCurrentDocument()
        }
    }

    /// Launch, scans and searches can all report the same damaged index. One rebuild covers them.
    func recoverSearchIndex() {
        if !searchSession.isRebuildingSearchIndex { rebuildSearchIndex() }
    }

    /// Rebuilds the disposable local SQLite search & backlinks database transactionally across connected
    /// libraries without unlinking a live database handle and without touching user files or review history.
    /// Overlapping rebuild requests coalesce cleanly inside `SearchIndexCoordinator`.
    public func rebuildSearchIndex() {
        let currentLibraries = libraries
        _ = searchSession.rebuildSearchIndex(
            libraries: currentLibraries,
            hasActiveDocument: { [weak self] in self?.currentDocumentID != nil },
            hasSearchQuery: { [weak self] in
                guard let self else { return false }
                return !self.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            },
            onSettledRefresh: { [weak self, generation = monitoringGeneration] in
                guard let self else { return }
                for library in libraries where library.pendingCollectionIndex != nil {
                    Task { [weak self] in await self?.confirmCollectionIndex(for: library, generation: generation) }
                }
                if !self.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.executeSearchNow()
                }
                self.refreshBacklinksForCurrentDocument()
            }
        )
    }

    // MARK: - Changes Queries & Selection

    public func selectRecentlyChanged(scope: FullTextSearchScope? = nil) {
        if let scope {
            recentChanges.scope = scope
        }
        if middlePane == .recentlyChanged {
            recentChanges.ensureFresh()
        } else {
            middlePane = .recentlyChanged
        }
    }

    public func openRecentlyChangedItem(_ item: RecentlyChangedRowItem) {
        if let session = item.session, !item.files.isEmpty {
            if !recentChanges.expanded.insert(session).inserted { recentChanges.expanded.remove(session) }
            return
        }
        guard canOpenChange(item) else { return }
        if item.superseded {
            // Move to the newer version’s own row. The older edit keeps its place in the session.
            recentChanges.reveal(item.documentID)
            let rows = recentFeed
            if let index = rows.firstIndex(where: { $0.files.isEmpty && $0.available && $0.documentID == item.documentID }) {
                recentCursor.rows = rows
                recentCursor.index = index
            }
        }
        startDocumentOpen(DocumentOpenRequest(id: item.documentID, keepMiddlePane: true))
    }

    func canOpenChange(_ item: RecentlyChangedRowItem) -> Bool {
        guard item.files.isEmpty, !offlineLibraryIDs.contains(item.documentID.libraryID),
              library(for: item.documentID.libraryID) != nil else { return false }
        // An edit opens the file as it is now, even if it changed again after the row appeared.
        return item.editID == nil || latestSnapshotsByLibrary[item.documentID.libraryID]?.documents[item.documentID] != nil
    }

    func canCompareChange(_ item: RecentlyChangedRowItem) -> Bool {
        guard item.available, canOpenChange(item), let current = comparisonTarget(item) else { return false }
        return readerComparisonMatches(item) || inbox.comparableRevisions[item.documentID] == current
    }

    /// The file’s scanned version, if the row still lists it. Rows can rebuild after a newer scan lands.
    private func comparisonTarget(_ item: RecentlyChangedRowItem) -> String? {
        let current = latestSnapshotsByLibrary[item.documentID.libraryID]?.documents[item.documentID]?.revision
        return item.revision == nil || item.revision == current ? current : nil
    }

    /// The reader can still show an earlier version while a newer one waits to load. Offer its
    /// comparison only when it ends at the version this row lists.
    func readerComparisonMatches(_ item: RecentlyChangedRowItem) -> Bool {
        guard currentDocumentID == item.documentID, canCompareCurrentDocumentChanges, let comparison = currentDocumentComparison,
              comparison.documentID == item.documentID, let current = comparisonTarget(item) else { return false }
        return comparison.currentRevision == current
    }

    func compareChange(_ item: RecentlyChangedRowItem) {
        guard canCompareChange(item) else { return }
        if readerComparisonMatches(item) {
            isDocumentChangesPresented = true
        } else {
            startDocumentOpen(DocumentOpenRequest(id: item.documentID, keepMiddlePane: true, compareLastRead: true))
        }
    }

    func invalidateRecentlyChangedItems(purgeStaleCache: Bool) {
        recentChanges.invalidate(purgeStaleCache: purgeStaleCache)
    }

    public func showBanner(_ message: String, detail: String? = nil, kind: StatusBanner.Kind = .info) {
        banners.showBanner(message, detail: detail, kind: kind)
    }

    // MARK: - Library Management & Exclusions

    public func library(for id: UUID) -> LibraryRecord? {
        libraries.first { $0.id == id }
    }

    public func suggestedExclusionFolders(for libraryID: UUID) -> [String] {
        let tree = folderTreesByLibrary[libraryID] ?? []
        return LibraryFolderSuggestionAdapter.suggestedFolderPaths(from: tree)
    }

    public func openExclusionsEditor(for libraryID: UUID) {
        exclusionsEditorLibrary = library(for: libraryID)
    }

    @discardableResult
    public func updateLibraryExclusions(id: UUID, exclusions: [String]) -> Bool {
        guard let index = libraries.firstIndex(where: { $0.id == id }) else { return false }
        do {
            guard let updated = try WorkspaceLibraries.changingExclusions(exclusions, for: id, in: libraries, persist: {
                try persistStateSnapshot(
                    libraries: $0, selectedSidebar: selectedSidebar, currentDocument: currentDocumentID
                )
            }) else {
                exclusionsEditorLibrary = nil
                return true
            }
            libraries = updated
        } catch {
            refreshMCPAccessState()
            showBanner(
                "Could not save exclusions for “\(libraries[index].displayName)”: \(error.localizedDescription)",
                kind: .warning
            )
            return false
        }

        let updatedLibrary = libraries[index]
        exclusionsEditorLibrary = nil
        pendingFullSearchResyncLibraryIDs.insert(id)
        mcpCatchUpRescanAttemptsByLibrary.removeValue(forKey: id)
        refreshMCPAccessState()
        libraryStateDidChange(id)

        scheduleLibraryMonitoring(.exclusionsChanged, id: id)
        showBanner("Updated exclusions for “\(updatedLibrary.displayName)” and rescanning.", kind: .info)
        return true
    }

    public func presentAddLibraryPanel() {
        guard welcomeFlow.setupLibraryID == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Add Library Folder"
        panel.prompt = "Add Library"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        let first = !welcomeFlow.isComplete && libraries.isEmpty
        panel.allowsMultipleSelection = !first
        panel.canCreateDirectories = false
        if panel.runModal() == .OK {
            if first, let url = panel.url {
                addChosenLibrary(url: url)
            } else {
                addLibraries(urls: panel.urls)
            }
        }
    }

    func presentOpenSTLPanel() {
        let panel = NSOpenPanel()
        panel.title = "Open STL Model"
        panel.prompt = "Open"
        panel.allowedContentTypes = [STLPreviewRequest.contentType]
        if panel.runModal() == .OK, let url = panel.url { openStandaloneSTL(url: url) }
    }

    func openStandaloneSTL(url: URL) { activeSTLPreview = .standalone(url: url) }

    public func presentReconnectPanel(for libraryID: UUID) {
        guard let library = library(for: libraryID) else { return }
        if library.isSample {
            welcomeFlow.sampleRecovery = library.rootURL.deletingLastPathComponent()
            return
        }
        let panel = NSOpenPanel()
        panel.title = "Reconnect “\(libraryLabel(for: libraryID))”"
        panel.message = reconnectPanelMessage(for: libraryID)
        panel.prompt = "Reconnect"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            reconnectLibrary(id: libraryID, to: url)
        }
    }

    @discardableResult
    public func addLibraries(urls: [URL]) -> [LibraryRecord] {
        var added: [LibraryRecord] = []
        for url in urls {
            if let record = addLibrary(url: url) {
                added.append(record)
            }
        }
        return added
    }

    @discardableResult
    public func addLibrary(url: URL, customName: String? = nil) -> LibraryRecord? {
        // Only the interactive import sheets join the welcome flow. A completed
        // import must always be able to register its published folder.
        addLibrary(url: url, customName: customName, offerSetup: showsBearImport || showsVaultImport,
                   captureIdentity: LibraryRootIdentity.capture(at:))
    }

    func addLibrary(url: URL, customName: String?, sample: Bool = false, offerSetup: Bool = false,
                    captureIdentity: (URL) -> LibraryRootIdentity?) -> LibraryRecord? {
        if let workspaceError {
            showBanner(workspaceError.localizedDescription, kind: .warning)
            return nil
        }
        let canonical: URL
        let identity: LibraryRootIdentity
        switch WorkspaceLibraries.validate(url, among: libraries) {
        case .available(let root):
            guard let captured = captureIdentity(root) else { fallthrough }
            canonical = root
            identity = captured
        case .unavailable:
            let name = url.lastPathComponent
            let folder = name.isEmpty || name == "/" ? "that folder" : "“\(name)”"
            showBanner("We couldn’t open \(folder). Check that you can open it in Finder, then try again.", kind: .warning)
            return nil
        case .overlap(let overlap):
            let existing = overlap.existingLibrary
            if existing.isSample {
                showBanner("This folder overlaps with Field Notes. Hide the sample in the sidebar first.", kind: .warning)
                return nil
            }
            if case .insideExisting(_, let subpath) = overlap,
               canShowFolderInSidebar(subpath, in: existing) {
                listFilterQuery = ""
                expandDestination(libraryID: existing.id, directory: subpath)
                selectSidebar(.folder(libraryID: existing.id, relativePath: subpath))
                vaultFolderReveal = DocumentID(libraryID: existing.id, relativePath: subpath)
                showBanner(overlap.explanation, kind: .info)
            } else {
                selectSidebar(.library(existing.id))
                showBanner(overlap.explanation(canOpenSubpath: false), kind: .info)
            }
            return nil
        }

        let bookmark = try? canonical.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let displayName = (customName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? canonical.lastPathComponent
        var record = LibraryRecord(
            displayName: displayName,
            rootPath: canonical.path,
            bookmarkData: bookmark,
            rootIdentity: identity
        )
        noteDrafts.park()
        if sample { record.sampleVersion = 1 }
        if libraries.isEmpty {
            if offerSetup, !welcomeFlow.isComplete { welcomeFlow.setupLibraryID = record.id }
            else { focusFirstResultIn = record.id }
        }
        libraries.insert(record, at: libraries.firstIndex(where: \.isSample) ?? libraries.endIndex)
        welcomeFlow.complete(persistImmediately: false)
        middlePane = .documents
        selectedSidebar = .library(record.id)
        saveImmediately()
        refreshMCPAccessState()

        scheduleLibraryMonitoring(.added, id: record.id)
        return record
    }

    private func canShowFolderInSidebar(_ subpath: String, in library: LibraryRecord) -> Bool {
        guard !subpath.isEmpty, !offlineLibraryIDs.contains(library.id),
              !LibraryFileSystem.isPathExcluded(relativePath: subpath, exclusions: library.exclusions, isDirectory: true)
        else { return false }
        // A first scan can still be in progress when a second folder is chosen.
        return latestSnapshotsByLibrary[library.id]?.folders.contains(subpath) ?? true
    }

    private func scheduleLibraryMonitoring(_ change: WorkspaceLibraries.MonitoringChange, id: UUID) {
        let generation = monitoringGeneration
        let monitoringReady = ensureMonitoringEventLoopStarted()
        scanningLibraryIDs.insert(id)
        lastMonitoringTask = WorkspaceLibraries.monitor(
            change, libraryID: id, using: changeMonitor, after: monitoringReady, baseline: { [weak self] in self?.libraryBaselines[id] }
        ) { [weak self] in
            guard let self, self.monitoringGeneration == generation else { return nil }
            return self.library(for: id)
        }
    }

    public func reconnectLibrary(id: UUID, to newURL: URL) {
        guard let index = libraries.firstIndex(where: { $0.id == id && !$0.isSample }) else { return }
        let canonical: URL
        switch WorkspaceLibraries.validate(newURL, among: libraries, reconnecting: id) {
        case .available(let root):
            canonical = root
        case .unavailable:
            showBanner("Selected folder is unavailable.", kind: .warning)
            return
        case .overlap(let overlap):
            showBanner(overlap.reconnectExplanation, kind: .warning)
            return
        }

        let candidateIdentity: LibraryRootIdentity
        let didReplaceRoot: Bool
        switch evaluateM4RootGuard(for: libraries[index], candidateURL: canonical, context: .reconnect) {
        case .allowed(let verifiedCandidateIdentity, let replacedRoot):
            candidateIdentity = verifiedCandidateIdentity
            didReplaceRoot = replacedRoot
        case .missing(let message):
            showBanner(message, kind: .warning)
            return
        case .alreadyBlocked:
            if let message = blockedMismatchedRootByLibrary[id]?.message {
                showBanner(message, kind: .warning)
            }
            return
        case .blocked(_, let message):
            showBanner(message, kind: .warning)
            return
        }

        let revocationOutcome = prepareRevokeMCPAccess(for: id)
        if case .failed(let error) = revocationOutcome {
            refreshMCPAccessState()
            showBanner(
                "Could not reconnect “\(libraries[index].displayName)” because agent access could not be turned off: \(error.localizedDescription)",
                kind: .warning
            )
            return
        }

        let bookmark = try? canonical.bookmarkData()
        let previousRootPath = libraries[index].rootPath
        let previousBookmark = libraries[index].bookmarkData
        let previousReset = libraries[index].pendingReviewReset
        let previousRootIdentity = libraries[index].rootIdentity
        let previousLastDocumentPath = libraries[index].lastDocumentPath
        let previousDocumentFolds = libraries[index].documentFolds
        let previousBaseline = libraryBaselines[id]
        libraries[index].rootPath = canonical.path
        libraries[index].bookmarkData = bookmark
        libraries[index].rootIdentity = candidateIdentity
        if didReplaceRoot {
            libraries[index].pendingReviewReset = .queueAndInbox
            libraries[index].lastDocumentPath = nil
            libraries[index].documentFolds = nil
            libraryBaselines[id] = nil
        }
        do {
            try persistCurrentState()
        } catch {
            libraries[index].rootPath = previousRootPath
            libraries[index].bookmarkData = previousBookmark
            libraries[index].pendingReviewReset = previousReset
            libraries[index].rootIdentity = previousRootIdentity
            libraries[index].lastDocumentPath = previousLastDocumentPath
            libraries[index].documentFolds = previousDocumentFolds
            libraryBaselines[id] = previousBaseline
            refreshMCPAccessState()
            let suffix: String
            switch revocationOutcome {
            case .revoked(hadConfiguredGrant: true):
                suffix = " Agent access was turned off."
            case .revoked(hadConfiguredGrant: false), .grantStoreInvalidFailClosed, .failed:
                suffix = ""
            }
            showBanner(
                "Could not save reconnected folder for “\(libraries[index].displayName)”: \(error.localizedDescription)\(suffix)",
                kind: .warning
            )
            return
        }

        let needsReplacementReset = didReplaceRoot || cleanReplacementResetState[id] == .needsReviewResetAndBaseline
        if needsReplacementReset {
            clearStaleStateAfterCleanRootReplacement(
                for: id, restartMonitor: false, queueAlreadyReset: libraries[index].pendingReviewReset == .inboxOnly
            )
        } else {
            clearBlockedMismatchedRootState(for: id)
            if canonical.path != previousRootPath || previousRootIdentity == nil {
                resetLoadedDocumentPipelinePreservingSelection(for: id)
            }
            diagramWindows.close(libraryID: id)
            offlineLibraryIDs.remove(id)
            pendingFullSearchResyncLibraryIDs.insert(id)
            mcpCatchUpRescanAttemptsByLibrary.removeValue(forKey: id)
            libraryStateDidChange(id)
        }
        let updatedLibrary = libraries[index]
        let savedBaseline = libraryBaselines[id]
        refreshMCPAccessState()
        switch revocationOutcome {
        case .revoked(hadConfiguredGrant: true):
            showBanner(
                "Reconnected “\(updatedLibrary.displayName)”. Agent access was turned off.",
                kind: .info
            )
        case .grantStoreInvalidFailClosed:
            showBanner(
                "Reconnected “\(updatedLibrary.displayName)”. Agent sharing settings are invalid and all libraries remain private until reset.",
                kind: .warning
            )
        case .revoked(hadConfiguredGrant: false), .failed:
            showBanner("Reconnected “\(updatedLibrary.displayName)”.", kind: .info)
        }

        let generation = monitoringGeneration
        let monitoringReady = ensureMonitoringEventLoopStarted()
        scanningLibraryIDs.insert(id)
        reconnecting[id, default: 0] += 1
        lastMonitoringTask = Task { [weak self] in
            guard let self else { return }
            defer {
                let remaining = self.reconnecting[id, default: 1] - 1
                self.reconnecting[id] = remaining > 0 ? remaining : nil
            }
            @MainActor func currentRegistration() -> LibraryRecord? {
                guard !Task.isCancelled, self.monitoringGeneration == generation,
                      self.cleanReplacementResetState[id] != .needsReviewResetAndBaseline,
                      self.blockedMismatchedRootByLibrary[id] == nil,
                      let live = self.library(for: id), live.rootPath == updatedLibrary.rootPath,
                      live.rootIdentity == updatedLibrary.rootIdentity else { return nil }
                return live
            }
            await monitoringReady.value
            guard !Task.isCancelled, self.monitoringGeneration == generation else { return }
            await self.cleanReplacementResetTasks[id]?.value
            guard let currentLib = currentRegistration() else { return }
            let result: Result<LibraryScanOutcome, LibraryScanError>
            if needsReplacementReset || previousRootIdentity == nil {
                // An explicitly approved legacy reconnect can establish a new binding.
                // The retired watcher may still know an identity the record lacked.
                let baseline = needsReplacementReset ? nil : self.libraryBaselines[id] ?? savedBaseline
                result = await self.changeMonitor.startMonitoring(currentLib, baseline: baseline)
            } else {
                result = await self.changeMonitor.reconnectLibrary(
                    currentLib,
                    baseline: self.libraryBaselines[id] ?? savedBaseline
                )
            }
            guard !Task.isCancelled, self.monitoringGeneration == generation, self.library(for: id) != nil else {
                await self.changeMonitor.stopMonitoring(libraryID: id)
                return
            }
            // A later reconnect can already own the monitor for this same ID.
            guard currentRegistration() != nil else { return }
            if case .success(let outcome) = result {
                self.scanningLibraryIDs.remove(id)
                let didMutate = await self.consumePendingMCPReviewRequests(forLibraryID: id)
                guard currentRegistration() != nil else { return }
                if didMutate {
                    await self.refreshReviewInboxFromStore()
                    guard currentRegistration() != nil else { return }
                }
                if let current = self.currentDocumentID,
                   current.libraryID == id,
                   self.loadedDocument == nil {
                    let target = outcome.reconciliation?.renamed[current] ?? current
                    if outcome.snapshot.isAwaitingContent(target) {
                        self.currentDocumentID = target
                        return
                    }
                    if outcome.snapshot.documents[current] != nil {
                        self.openDocument(current, recordHistory: false, keepMiddlePane: !self.isReviewInboxSelected, userInitiated: false)
                    } else if let renamedTarget = outcome.reconciliation?.renamed[current],
                              outcome.snapshot.documents[renamedTarget] != nil {
                        self.openDocument(renamedTarget, recordHistory: false, keepMiddlePane: !self.isReviewInboxSelected, userInitiated: false)
                    } else if previousRootIdentity?.matches(candidateIdentity) != true {
                        // Without a verified match, this path may name an unrelated file.
                        self.clearActiveDocument()
                    }
                    // In the same folder, keep the selection so the reader can say this file is missing.
                }
            }
        }
    }

    public func renameLibrary(id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = libraries.firstIndex(where: { $0.id == id }) else { return }
        let nameChanged = libraries[index].displayName != trimmed
        libraries[index].displayName = trimmed
        if nameChanged {
            invalidateRecentlyChangedItems(purgeStaleCache: false)
        }
        saveImmediately()
        Task { [weak self] in
            await self?.refreshReviewInboxFromStore()
        }
    }

    public func moveLibrary(id: UUID, offset: Int) {
        guard let currentIndex = libraries.firstIndex(where: { $0.id == id }) else { return }
        let targetIndex = currentIndex + offset
        guard libraries.indices.contains(targetIndex), !libraries[currentIndex].isSample, !libraries[targetIndex].isSample else { return }
        let item = libraries.remove(at: currentIndex)
        libraries.insert(item, at: targetIndex)
        saveImmediately()
    }

    public func libraryRemovalBlocker(for id: UUID) -> AppEditorController.LibraryRemovalBlocker? {
        sourceEditor.libraryRemovalBlocker(for: id)
    }

    private func finishLibraryRemoval(_ id: UUID) async {
        await persistence.removeBearRecord(libraryID: id)
        let queueCleared = await purgeMCPReviewRequests(forLibraryID: id)
        var inboxCleared = false
        if let reviewInboxStore {
            do {
                try await reviewInboxStore.removeLibrary(id)
                inboxCleared = true
            } catch {
                CrashReporting.record(error, operation: "review_store.remove_library")
                let message = "Could not clear review state for removed library: \(error.localizedDescription)"
                reviewStoreErrorMessage = message
                showBanner(message, kind: .warning)
            }
        }
        let recordsCleared = await purgeM4Stores(forLibraryID: id)
        do {
            try await checkpoints.remove(id)
        } catch {
            CrashReporting.record(error, operation: "checkpoint.remove")
            showBanner("Neon Ink couldn’t clear the scan history for this library. It will try again at launch.", kind: .warning)
            return
        }
        guard queueCleared, inboxCleared, recordsCleared, !Task.isCancelled,
              persistence.hasPendingRemoval(id) else { return }
        pendingLibraryRemovals.remove(id)
        saveImmediately()
    }

    public func removeLibrary(id: UUID) {
        if pendingOpenID?.libraryID == id || documentDownload?.library.id == id { cancelPendingOpen() }
        guard let lib = library(for: id) else { return }

        if let blocker = sourceEditor.libraryRemovalBlocker(for: id) {
            showBanner(blocker.warningMessage(forLibraryName: lib.displayName), kind: .warning)
            return
        }

        let revocationOutcome = prepareRevokeMCPAccess(for: id)
        if case .failed(let error) = revocationOutcome {
            refreshMCPAccessState()
            showBanner(
                "Could not remove “\(lib.displayName)” because agent access could not be turned off: \(error.localizedDescription)",
                kind: .warning
            )
            return
        }

        let candidateLibraries = libraries.filter { $0.id != id }
        let candidateSidebar: SidebarSelection = (selectedSidebar.libraryID == id) ? .allLibraries : selectedSidebar
        let candidateDocument: DocumentID? = (currentDocumentID?.libraryID == id) ? nil : currentDocumentID

        pendingLibraryRemovals.insert(id)
        do {
            try persistStateSnapshot(
                libraries: candidateLibraries,
                selectedSidebar: candidateSidebar,
                currentDocument: candidateDocument
            )
        } catch {
            pendingLibraryRemovals.remove(id)
            refreshMCPAccessState()
            let suffix: String
            switch revocationOutcome {
            case .revoked(hadConfiguredGrant: true):
                suffix = " Agent access was turned off."
            case .revoked(hadConfiguredGrant: false), .grantStoreInvalidFailClosed, .failed:
                suffix = ""
            }
            showBanner(
                "Could not remove “\(lib.displayName)” because app state could not be saved: \(error.localizedDescription)\(suffix)",
                kind: .warning
            )
            return
        }

        discardFavorites(in: id)
        readingPositions.discard(in: id)
        try? researchService.revokeFolderGrant(for: id)
        suggestionService.revoke(for: id)
        libraries = candidateLibraries
        if welcomeFlow.setupLibraryID == id { welcomeFlow.setupLibraryID = nil }
        let returnAfterRemoval = welcomeFlow.tour.flatMap { $0.sampleID == id ? $0.origin : nil }
        if welcomeFlow.tour?.sampleID == id || welcomeFlow.tour?.homeID == id {
            leaveFieldNotesTour()
        }
        documentsByLibrary[id] = nil
        folderTreesByLibrary[id] = nil
        latestSnapshotsByLibrary[id] = nil
        reviewNeedsFullSync.remove(id)
        pendingIndexUpdates[id] = nil
        libraryCatalogRevisions[id] = nil
        libraryInventoryRevisions[id] = nil
        libraryIndexRevisions[id] = nil
        pendingItemScans[id] = nil
        if lastTrashedItem?.libraryID == id { lastTrashedItem = nil; itemFeedback.recovery = nil }
        if itemFeedback.receipt?.target.id.libraryID == id { itemFeedback.receipt = nil }
        libraryBaselines[id] = nil
        forgetCheckpoint(id)
        diagramWindows.close(libraryID: id)
        offlineLibraryIDs.remove(id)
        scanningLibraryIDs.remove(id)
        pendingFullSearchResyncLibraryIDs.remove(id)
        mcpCatchUpRescanAttemptsByLibrary.removeValue(forKey: id)
        humanSaveRescanTasks.removeValue(forKey: id)?.cancel()
        humanSavePendingDirtyPaths.removeValue(forKey: id)
        pendingEditorSaves = pendingEditorSaves.filter { $0.key.libraryID != id }
        clearBlockedMismatchedRootState(for: id)
        cleanReplacementResetState.removeValue(forKey: id)
        cleanReplacementResetTasks.removeValue(forKey: id)?.cancel()
        history.removeLibrary(id)

        if exclusionsEditorLibrary?.id == id {
            exclusionsEditorLibrary = nil
        }
        if activeSTLPreview?.libraryID == id { activeSTLPreview = nil }
        if sharingEditorLibrary?.id == id {
            sharingEditorLibrary = nil
        }
        reconcileSidebar(candidateSidebar)
        if searchScope == .library(id) {
            searchScope = .allLibraries
        }
        if reviewInboxScope == .library(id) {
            reviewInboxScope = .allLibraries
        }
        recentChanges.removeLibrary(id)
        inbox.invalidate(libraryID: id)
        if libraries.isEmpty {
            reviewBaselineEstablished = false
        }
        libraryStateDidChange(id)
        if currentDocumentID?.libraryID == id {
            clearActiveDocument()
            persistTask?.cancel()
        }
        if let returnAfterRemoval { restoreTourOrigin(returnAfterRemoval) }
        refreshMCPAccessState()

        let removed = "Removed “\(lib.displayName)” from Neon Ink. Your files and folders are unchanged."
        let removalBanner: UUID
        if case .grantStoreInvalidFailClosed = revocationOutcome {
            removalBanner = banners.showBanner(removed + " Agent sharing settings still need to be reset.", kind: .warning)
        } else {
            removalBanner = banners.showBanner(removed)
        }
        let cleanupTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.activeRemoveLibraryTasks.removeValue(forKey: id)
            }
            await self.sourceEditor.settlePendingWork(forLibraryID: id)
            await self.changeMonitor.stopMonitoring(libraryID: id)
            try? await self.searchCoordinator.removeLibrary(id)
            await self.revisionOpenTask?.value
            await self.finishLibraryRemoval(id)
            if !self.pendingLibraryRemovals.contains(id), self.statusBanner?.id == removalBanner, self.statusBanner?.kind == .info {
                self.showBanner(removed + " Neon Ink cleared this library’s unsaved changes, private notes, shared comments and approvals.", kind: .info)
            }
            await self.refreshReviewInboxFromStore()
            if self.isSearchSelected && !self.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.executeSearchNow()
            }
            self.refreshBacklinksForCurrentDocument()
        }
        activeRemoveLibraryTasks[id] = cleanupTask
        lastRemoveLibraryTask = cleanupTask
    }

    public func refreshAllLibraries() {
        for lib in libraries {
            scanLibrary(id: lib.id)
        }
    }

    public func scanLibrary(
        id: UUID, forceFullHash: Bool = true, onFinish: (@MainActor (_ found: Bool) -> Void)? = nil
    ) {
        guard library(for: id) != nil else { return }
        let generation = monitoringGeneration
        let monitoringReady = ensureMonitoringEventLoopStarted()
        scanningLibraryIDs.insert(id)
        let savedBaseline = libraryBaselines[id]
        lastMonitoringTask = Task { [weak self] in
            guard let self else { return }
            await monitoringReady.value
            guard !Task.isCancelled, self.monitoringGeneration == generation else { return }
            guard let registered = self.library(for: id) else { return }
            let retryReset = self.cleanReplacementResetState[id] == .needsReviewResetAndBaseline
            if retryReset {
                if self.cleanReplacementResetTasks[id] == nil {
                    self.scheduleReplacementReset(for: id, restartMonitor: false, queueAlreadyReset: registered.pendingReviewReset == .inboxOnly)
                }
                guard let reset = self.cleanReplacementResetTasks[id] else { return }
                await reset.value
                guard !Task.isCancelled, !reset.isCancelled, self.monitoringGeneration == generation,
                      let live = self.library(for: id), live.rootIdentity == registered.rootIdentity,
                      self.cleanReplacementResetTasks[id] == nil else { return }
                if self.cleanReplacementResetState[id] == .needsReviewResetAndBaseline {
                    onFinish?(false)
                    return
                }
            }
            // A clean replacement always starts a new watcher. Avoid another
            // suspension between validating its reset and claiming the scan.
            let isMonitored = retryReset ? false : await self.changeMonitor.isMonitoring(libraryID: id)
            guard !Task.isCancelled, self.monitoringGeneration == generation else { return }
            guard let currentLib = self.library(for: id) else { return }
            let requested = self.pendingEditorSaves.filter { $0.key.libraryID == id }
            let result: Result<LibraryScanOutcome, LibraryScanError>
            if retryReset {
                guard self.cleanReplacementResetState[id] == .needsBaselineOnly else { return }
                self.librariesNeedingFreshScan.remove(id)
                result = await self.changeMonitor.startMonitoring(currentLib, baseline: nil)
            } else if self.librariesNeedingFreshScan.remove(id) != nil {
                result = await self.changeMonitor.startMonitoring(currentLib, baseline: self.libraryBaselines[currentLib.id] ?? savedBaseline)
            } else if isMonitored {
                result = await self.changeMonitor.rescan(libraryID: currentLib.id, forceFullHash: forceFullHash)
            } else {
                result = await self.changeMonitor.startOrRefresh(currentLib, baseline: self.libraryBaselines[currentLib.id] ?? savedBaseline)
            }
            guard !Task.isCancelled, self.monitoringGeneration == generation, self.library(for: id) != nil else {
                await self.changeMonitor.stopMonitoring(libraryID: id)
                return
            }
            self.trackNewNoteScan(result)
            switch result {
            case .success: onFinish?(true)
            case .failure(.cancelled): break
            case .failure: onFinish?(false)
            }
            // Redundant rescans may emit no event. Keep the first scan visible until its inventory arrives.
            if case .success = result, self.latestSnapshotsByLibrary[id] != nil {
                self.scanningLibraryIDs.remove(id)
            }
            // A superseding scan may already have delivered the same inventory.
            // A redundant refresh emits no event, so release its gate here too.
            if case .success(let outcome) = result, self.pendingItemScans[id] != nil,
               self.latestSnapshotsByLibrary[id]?.hasSameItemInventory(as: outcome.snapshot) == true {
                self.pendingItemScans[id] = nil
            }
            if !requested.isEmpty {
                await self.finishEditorSaveScan(result, requested: requested)
            }
        }
    }

    // MARK: - Document Listing & Selection

    public var visibleDocuments: [DocumentItem] {
        WorkspaceDocumentList.documents(
            in: documentScope, filter: listFilterQuery, libraries: browsingLibraries, documentsByLibrary: connectedDocuments,
            favorites: documentScope == .favorites ? Set(favorites.keys.filter(isFavorite)) : [],
            collection: collectionIDs,
            libraryLabels: (documentScope == .favorites || activeCollection != nil) && !listFilterQuery.isEmpty
                ? Dictionary(uniqueKeysWithValues: libraries.map { ($0.id, libraryLabel(for: $0.id)) }) : [:]
        )
    }

    /// A rescan or a delayed open can change the location underneath a draft.
    /// It must not redirect the visible list and its commands away from the writer.
    func reconcileSidebar(_ selection: SidebarSelection) {
        if noteDrafts.active != nil { noteDrafts.previousSidebar = selection }
        selectedSidebar = selection
    }

    public func selectSidebar(_ selection: SidebarSelection) {
        cancelPendingOpen()
        noteDrafts.park()
        closeWhatsNew()
        let previousLibraryID = selectedSidebar.libraryID
        middlePane = .documents
        selectedSidebar = selection

        // Finish naming before a different library restores its document or
        // clears the editor. A newer selection cancels only the restoration.
        if case .library(let libID) = selection, libID != previousLibraryID {
            if newNoteTitle != nil || sourceEditor.session.pendingFileMove != nil {
                openPreflightTask = Task {
                    await finishNewNoteTitle()
                    guard !Task.isCancelled, selectedSidebar == selection else { return }
                    openPreflightTask = nil
                    restoreLibrarySelection(libID)
                }
            } else {
                restoreLibrarySelection(libID)
            }
        }
        scheduleSave()
    }

    private func restoreLibrarySelection(_ id: UUID) {
        guard let library = library(for: id) else { return }
        if let lastDoc = library.lastDocumentID {
            if currentDocumentID != lastDoc {
                openDocument(lastDoc, recordHistory: true, userInitiated: false)
            }
        } else if currentDocumentID?.libraryID != id {
            clearActiveDocument()
        }
    }

    /// Navigation starts here. It replaces an open still in progress and any
    /// jump the reader hasn't made, even one waiting for a render or saved folds.
    func cancelPendingOpen() {
        sourceEditor.cancelReaderJump()
        newNotePermit?.revoke()
        if pendingLinkChoice?.inlineImageDownload != nil { pendingLinkChoice = nil }
        documentDownload = nil
        openPreflightTask?.cancel()
        openPreflightTask = nil
        pendingOpen = nil
    }

    public func clearActiveDocument() {
        if let id = currentDocumentID?.libraryID, library(for: id)?.isSample == true, selectedSidebar.libraryID != id {
            history.removeLibrary(id)
        }
        flushReadingPositions(leavingDocument: true)
        cancelPendingOpen()
        resumeDestination = nil
        sourceEditor.documentWillChange()
        documentReview.reset()
        pipeline.reset()
        currentDocumentID = nil
        currentDocumentReviewState = nil
        currentDocumentComparison = nil
        isDocumentChangesPresented = false
        activeHeadingID = nil
        backlinksState = .noDocumentSelected
        presentationState.reset()
        find.clearMatches()
        scheduleSave()
    }

    private func canLoadAfterRootReset(_ id: DocumentID, token: UInt64) async -> Bool {
        if cleanReplacementResetState[id.libraryID] == .needsReviewResetAndBaseline {
            await cleanReplacementResetTasks[id.libraryID]?.value
        }
        guard !Task.isCancelled, activeLoadToken == token, currentDocumentID == id else { return false }
        return cleanReplacementResetState[id.libraryID] != .needsReviewResetAndBaseline
    }

    /// Only the visible document workspace consumes this intent. Restoring a
    /// window, refreshing after Save or closing What's New must respect Read.
    func presentDefaultMarkdownMode() async {
        guard let target = pendingLivePreviewID, loadedDocument?.id == target,
              currentDocumentID == target, !isPresentingWhatsNew else { return }
        // A reload of the same note does not restart the SwiftUI task keyed
        // by document ID. Finish the new revision's probe before consuming it.
        while true {
            let token = activeLoadToken
            await sourceEditor.waitForDraftProbe()
            guard !Task.isCancelled, pendingLivePreviewID == target,
                  loadedDocument?.id == target, currentDocumentID == target, !isPresentingWhatsNew else { return }
            if token == activeLoadToken { break }
            await documentLoadTask?.value
        }
        pendingLivePreviewID = nil
        if sourceEditor.hasRecoverableDraft, !sourceEditor.isEditing {
            sourceEditor.recoveryMode = navigationDestination?.mode
        }
        guard sourceEditor.canBeginEditing, !sourceEditor.isEditing, !showSourceView,
              !sourceEditor.hasRecoverableDraft, !sourceEditor.hasUnpersistedBuffer,
              !find.isPresented, !isDocumentChangesPresented else {
            navigationDestination = nil
            return
        }
        openingInEditorID = target
        sourceEditor.selectMode(navigationDestination?.mode ?? .live)
    }

    /// The editor mode a newly opened note is heading for. Read must not stand
    /// in for it. Switching modes in an open note keeps Read up until the editor is ready.
    var openingMode: MarkdownWorkspaceMode? {
        guard let id = currentDocumentID, id.format == .markdown, !sourceEditor.isEditing,
              loadedDocument != nil || isLoadingDocument else { return nil }
        if pendingLivePreviewID == id {
            let mode = navigationDestination?.mode ?? .live
            return mode == .read ? nil : mode
        }
        return openingInEditorID == id && sourceEditor.isOpening ? sourceEditor.resumeMode : nil
    }

    /// Whether the selected note has reached the mode it opens in, with the
    /// images in view ready. A failed load also settles, on its error page.
    var isReaderSettled: Bool {
        guard let id = currentDocumentID else { return true }
        guard let loadedDocument else { return !isLoadingDocument }
        guard loadedDocument.id == id, pendingLivePreviewID != id, !sourceEditor.isOpening else { return false }
        if sourceEditor.mode == .live {
            guard let preview = sourceEditor.readingPosition.view?.livePreview else { return false }
            return !preview.isLoadingImages
        }
        return sourceEditor.isEditing || presentationMode != .richMarkdown || currentRenderedDocument(for: loadedDocument) != nil
    }

    func waitForNoteHistory() async {
        await revisionOpenTask?.value
    }

    func initialEditorSelection(for document: LoadedDocument) -> EditorSelection? {
        if let (id, selection) = noteDrafts.savedSelection, id == document.id {
            noteDrafts.savedSelection = nil
            return selection
        }
        if let entry = navigationDestination, entry.mode != .read, entry.documentID == document.id,
           entry.revision == document.contentRevision, let range = entry.selection {
            return EditorSelection(nsRange: range)
        }
        let anchor = currentLiveAnchor
        guard anchor.characterOffset > 0 || !anchor.snippet.isEmpty else { return nil }
        let source = EditorSourceNormalizer.normalizeToLF(document.sourceText)
        let ns = source as NSString
        let offset = UTF16TextUtilities.snapToInsertionBoundary(anchor.characterOffset, in: ns)
        if anchor.coordinateSpace == .editor || anchor.headingPath.isEmpty, !anchor.snippet.isEmpty,
           let match = EditorSourceChange.nearest(anchor.snippet, in: ns, to: offset) {
            return EditorSelection(location: UTF16TextUtilities.snapToInsertionBoundary(match, in: ns))
        }
        if anchor.coordinateSpace == .editor || anchor.snippet.isEmpty && anchor.headingPath.isEmpty {
            return EditorSelection(location: offset)
        }

        // Older releases recorded positions in the saved, rendered document.
        // Keep matches inside the original section, even for repeated prose.
        let snapshot = AnchorDocumentSnapshot.markdownSource(source)
        return EditorSelection(location: snapshot.sourceOffset(for: anchor, rendered: pipeline.rendering.current(for: document), revision: document.contentRevision))
    }

    public func openDocument(
        _ docID: DocumentID,
        recordHistory: Bool = true,
        targetAnchor: ReadingAnchor? = nil,
        targetSlug: String? = nil,
        keepMiddlePane: Bool = false,
        userInitiated: Bool = true,
        passage: SearchResultRowItem? = nil,
        navigation: NavigationEntry? = nil
    ) {
        // A passive retry after an offline launch still belongs to the same
        // session. Explicit opens always supply their own route or defaults.
        let resume = !userInitiated && resumeDestination?.documentID == docID ? resumeDestination : nil
        startDocumentOpen(DocumentOpenRequest(
            id: docID, recordHistory: recordHistory, targetAnchor: targetAnchor, targetSlug: targetSlug,
            keepMiddlePane: keepMiddlePane, userInitiated: userInitiated, passage: passage, navigation: navigation ?? resume
        ))
    }

    func startDocumentOpen(_ request: DocumentOpenRequest, tourSource: Bool = false) {
        let docID = request.id
        if request.userInitiated {
            leaveItemContext()
        } else if hasPendingReaderOpen {
            return
        }
        guard let target = library(for: docID.libraryID) else { return }
        // An explicit open from Finder or a note link takes priority over setup.
        if request.userInitiated {
            welcomeFlow.setupLibraryID = nil
            if request.direction == nil, let tour = welcomeFlow.tour, tour.sampleID != docID.libraryID { leaveFieldNotesTour() }
        }
        cancelPendingOpen()
        pendingOpen = request
        let token = activeLoadToken
        // Leave the current reader and editor intact throughout authorization and download.
        openPreflightTask = Task { [weak self, revisionOpenTask, generation = monitoringGeneration] in
            await revisionOpenTask?.value
            guard let self, !Task.isCancelled else { return }
            if request.userInitiated, docID != newNoteTitle?.id {
                await finishNewNoteTitle()
                guard !Task.isCancelled else { return }
            }
            // Refreshes and renames can change the visible file's token or ID.
            // Only passive opens depend on that token. New navigation cancels
            // the preflight task before it can commit an explicit open.
            @MainActor func stillCurrent() -> Bool {
                request.userInitiated || self.activeLoadToken == token
            }
            let allowed = await self.authorizeDocumentLoad(target, generation: generation, showMissingBanner: request.userInitiated)
            var ready = false
            if allowed, stillCurrent(), let live = self.library(for: docID.libraryID),
               live.exclusions == target.exclusions {
                ready = await self.prepareDocument(request, in: live, generation: generation)
            }
            guard !Task.isCancelled else { return }
            self.pendingOpen = nil
            self.openPreflightTask = nil
            guard ready, stillCurrent() else { return }
            if let direction = request.direction, let entry = request.navigation {
                guard self.commitHistory(direction, entry: entry, steps: request.steps) else { return }
            }
            if request.userInitiated {
                noteDrafts.park()
                isPresentingWhatsNew = false
            }
            if sourceEditor.newNoteFocus != docID { sourceEditor.newNoteFocus = nil; noteDrafts.savedSelection = nil }
            self.resumeDestination = nil
            self.navigationDestination = request.navigation
            self.passageSelection.returningSelection = request.navigation?.mode == .read ? request.navigation : nil
            self.searchDestination = request.passage
            self.beginDocumentLoad(request, tourSource: tourSource)
            await self.documentLoadTask?.value
        }
    }

    private func authorizeDocumentLoad(
        _ target: LibraryRecord,
        generation: UInt64,
        showMissingBanner: Bool
    ) async -> Bool {
        guard monitoringGeneration == generation,
              let live = library(for: target.id),
              live.rootPath == target.rootPath,
              target.rootIdentity == nil || live.rootIdentity == target.rootIdentity,
              case .allowed(didReplaceRoot: false) = await applyRootGuardAsync(
                  for: target.id,
                  context: .documentLoad,
                  showMissingBanner: showMissingBanner
              ) else { return false }
        return !Task.isCancelled && monitoringGeneration == generation
    }

    @ObservationIgnored private var pendingUsageOpen = false

    private func beginDocumentLoad(_ request: DocumentOpenRequest, tourSource: Bool) {
        let docID = request.id
        let recordHistory = request.recordHistory
        let targetAnchor = request.targetAnchor
        let targetSlug = request.targetSlug
        let keepMiddlePane = request.keepMiddlePane
        let userInitiated = request.userInitiated
        let compareLastRead = request.compareLastRead
        guard let libIndex = libraries.firstIndex(where: { $0.id == docID.libraryID }) else { return }
        flushReadingPositions(leavingDocument: true)

        let isSwitchingDocument = (currentDocumentID != docID)
        if isSwitchingDocument { pendingUsageOpen = true }
        // Web content can't be drawn into a picture, so HTML pages skip the handoff.
        if isSwitchingDocument, loadedDocument != nil, !presentationMode.isIsolatedHTML, isReaderSettled {
            readerHandoff.begin { [weak self] in self?.isReaderSettled ?? true }
        }
        if let old = currentDocumentID, old != docID {
            if old.libraryID != docID.libraryID, library(for: old.libraryID)?.isSample == true {
                history.removeLibrary(old.libraryID)
                if recordHistory { history.discardReturn(to: docID) }
                if let origin = welcomeFlow.tour?.origin {
                    selectedSidebar = tourDestination(origin, libraries: libraries, collections: savedSearches).sidebar
                    middlePane = origin.pane
                }
            } else if recordHistory {
                history.record(navigationEntry(old))
            }
        }
        // Search passages, links to a specific heading and Inbox reviews target
        // the full reader. Launch may supply a saved mode. Ordinary opens start in Live.
        let targetsReader = compareLastRead || navigationDestination?.mode == .read || searchDestination != nil || targetSlug?.isEmpty == false
            || (keepMiddlePane && isReviewInboxSelected)
        openingInEditorID = nil
        pendingLivePreviewID = !targetsReader && (isSwitchingDocument || loadedDocument == nil || navigationDestination?.mode != nil) ? docID : nil
        // A search result can target the note already open in Live. Close it
        // through the usual draft-preserving path so the match is visible.
        // On ordinary opens, preflight may have already recovered the target.
        let restoredTarget = sourceEditor.isEditing && sourceEditor.session.documentID == docID
        if targetsReader || (isSwitchingDocument && !restoredTarget) {
            sourceEditor.documentWillChange()
        }
        documentReview.reset()

        currentDocumentID = docID
        // Return in an empty filter should act on the note just opened, even
        // when navigation came from another app while the filter had focus.
        if userInitiated, !keepMiddlePane, listFilterQuery.isEmpty {
            documentsCursor = docID
            focusFirstResultIn = nil
        }
        dismissedChangeRevision = nil
        if keepMiddlePane, middlePane == .reviewInbox, userInitiated, reviewInboxEntries.contains(where: { $0.documentID == docID }) {
            selectInspector(.review)
        } else if isSwitchingDocument, !isDistractionFree, let pinnedInspector {
            selectInspector(pinnedInspector)
        }
        restoreInspector(navigationDestination?.inspector)
        currentDocumentRevision = nil
        currentDocumentReviewState = nil
        currentDocumentComparison = nil
        isDocumentChangesPresented = false
        libraries[libIndex].lastDocumentPath = docID.relativePath
        presentationState.reset()
        find.clearMatches()

        // Ensure sidebar scope doesn't hide the opened document when browsing libraries
        if !keepMiddlePane {
            if case .library(let scopedID) = selectedSidebar, scopedID != docID.libraryID {
                reconcileSidebar(.library(docID.libraryID))
            } else if case .folder(let scopedID, let folderPath) = selectedSidebar {
                if scopedID != docID.libraryID || LibraryFileSystem.pathSuffix(docID.relativePath, afterFolderPrefix: folderPath + "/") == nil {
                    reconcileSidebar(.library(docID.libraryID))
                }
            }
        }

        refreshBacklinksForCurrentDocument()

        let library = libraries[libIndex]
        pendingHeadingCheck = nil
        if let targetSlug, !targetSlug.isEmpty {
            pendingScrollTarget = .headingSlug(targetSlug)
        } else if let targetAnchor {
            pendingScrollTarget = .anchor(targetAnchor)
        } else {
            pendingScrollTarget = .characterOffset(0)
        }
        currentLiveAnchor = targetAnchor ?? ReadingAnchor()
        readingPositionUnresolved = targetAnchor == nil
        activeHeadingID = nil

        pipeline.load(
            docID, in: library, intent: .open(userInitiated: userInitiated), reviewStore: reviewInboxStore,
            selection: { [weak self] in self?.currentDocumentID },
            prepare: { [weak self] token in
                guard let self, await self.canLoadAfterRootReset(docID, token: token) else { return false }
                return await self.prepareReadingPosition(for: docID, token: token, explicitAnchor: targetAnchor != nil,
                                                         heading: targetSlug?.isEmpty == false)
            },
            validate: { [weak self] in await self?.validateRead(docID, showMissingBanner: userInitiated) == true },
            failed: { [weak self] error in
                self?.showBanner("Could not open \(docID.fileName): \(error.localizedDescription)", kind: .warning)
            }
        ) { [weak self] result, loadToken in
            guard let self else { return }
            let loaded = result.document
            if let tour = welcomeFlow.tour, tour.sampleID == loaded.id.libraryID {
                if tourSource {
                    welcomeFlow.tour?.step = .finished
                } else if tour.step == .find, loaded.id == tour.plan {
                    welcomeFlow.tour?.step = .ask
                }
            }
            self.currentDocumentReviewState = result.reviewState
            self.currentDocumentComparison = result.comparison
            await self.presentDocument(loaded, token: loadToken, reloading: false, priorRemap: nil)
            if compareLastRead, self.activeLoadToken == loadToken, self.canCompareCurrentDocumentChanges {
                self.isDocumentChangesPresented = true
            }
        }
        pendingDiagram = request.diagram.map { (activeLoadToken, $0) }
        pendingLinkHeading = navigationDestination?.linkHeading.map { (activeLoadToken, $0) }
        if let targetSlug, !targetSlug.isEmpty { pendingHeadingCheck = (activeLoadToken, targetSlug) }
        saveImmediately()
    }

    private func validateRead(_ id: DocumentID, showMissingBanner: Bool) async -> Bool {
        guard library(for: id.libraryID) != nil else { return false }
        let outcome = await applyRootGuardAsync(for: id.libraryID, context: .documentLoad, showMissingBanner: showMissingBanner)
        guard case .allowed(let didReplaceRoot) = outcome else { return false }
        return !didReplaceRoot
    }

    /// Reloads the currently open document after an external disk edit or rename without marking
    /// the revision read, while preserving reading anchor via `ReadingAnchorRemapper` and keeping
    /// prior last-read diff available.
    func reloadCurrentDocumentPreservingAnchor(
        for docID: DocumentID,
        skipEntryRootGuard: Bool = false
    ) {
        guard currentDocumentID == docID, let library = library(for: docID.libraryID) else { return }

        if renamedReadingDocument == docID { flushReadingPositions() }
        let diagram = pendingDiagram?.token == activeLoadToken ? pendingDiagram?.origin : nil
        let linkedHeading = pendingLinkHeading?.token == activeLoadToken ? pendingLinkHeading?.heading : nil
        let hadLoadedDocument = (loadedDocument != nil)
        let priorRemap: PendingReloadAnchorRemap? = {
            guard linkedHeading == nil else { return nil }
            guard !sourceEditor.isEditing, currentLiveAnchor.coordinateSpace != .editor else { return nil }
            if presentationMode == .richMarkdown, let rendered = renderedDocument {
                let priorSnapshot = AnchorDocumentSnapshot.renderedMarkdown(rendered)
                let context = ReadingAnchorRemapper.captureContext(for: currentLiveAnchor, in: priorSnapshot)
                return PendingReloadAnchorRemap(priorContext: context, priorSnapshot: priorSnapshot)
            } else if let loaded = loadedDocument {
                let priorSnapshot = AnchorDocumentSnapshot.source(text: loaded.sourceText, format: loaded.format)
                let context = ReadingAnchorRemapper.captureContext(for: currentLiveAnchor, in: priorSnapshot)
                return PendingReloadAnchorRemap(priorContext: context, priorSnapshot: priorSnapshot)
            }
            return nil
        }()

        if !hadLoadedDocument {
            pendingScrollTarget = .characterOffset(0)
            currentLiveAnchor = ReadingAnchor()
            readingPositionUnresolved = true
        }

        // Reconciliation can acknowledge a save while this load is still in flight.
        let editorSave = pendingEditorSaves[docID]
        pipeline.load(
            docID, in: library, intent: .reload, reviewStore: reviewInboxStore, comparison: loadedDocumentComparison,
            selection: { [weak self] in self?.currentDocumentID },
            prepare: { [weak self, revisionOpenTask, generation = monitoringGeneration] token in
                if !skipEntryRootGuard {
                    await revisionOpenTask?.value
                    guard let self, !Task.isCancelled, self.monitoringGeneration == generation,
                          self.activeLoadToken == token, self.currentDocumentID == docID,
                          await self.authorizeDocumentLoad(library, generation: generation, showMissingBanner: false) else { return false }
                }
                guard let self, await self.canLoadAfterRootReset(docID, token: token) else { return false }
                if hadLoadedDocument { return true }
                return await self.prepareReadingPosition(for: docID, token: token)
            },
            validate: { [weak self] in await self?.validateRead(docID, showMissingBanner: false) == true }
        ) { [weak self] result, loadToken in
            guard let self else { return }
            let loaded = result.document
            let loadedRevision = loaded.contentRevision
            // Only discard the comparison once the scan confirms both
            // identity and bytes, even if the reload finishes first.
            let savedState = editorSave?.revision == loadedRevision ? editorSave?.acknowledgedState : nil
            if result.changedWhileOpen { self.dismissedChangeRevision = nil }
            self.currentDocumentReviewState = savedState ?? result.reviewState
            self.currentDocumentComparison = savedState == nil ? result.comparison : nil
            if !hadLoadedDocument {
                self.presentationState.reset()
            }
            await self.presentDocument(loaded, token: loadToken, reloading: true, priorRemap: priorRemap)
        }
        pendingDiagram = diagram.map { (activeLoadToken, $0) }
        pendingLinkHeading = linkedHeading.map { (activeLoadToken, $0) }
    }

    private func presentDocument(_ loaded: LoadedDocument, token: UInt64, reloading: Bool, priorRemap: PendingReloadAnchorRemap?) async {
        if pendingUsageOpen {
            pendingUsageOpen = false
            usage.record([.opens: 1])
        }
        presentationState.applyLoadedDocument(loaded)
        if presentationMode.isIsolatedHTML { find.close() }
        sourceEditor.documentDidLoad()

        if presentationMode.isSourceMode, let priorRemap {
            let remapped = ReadingAnchorRemapper.remap(
                context: priorRemap.priorContext, from: priorRemap.priorSnapshot,
                to: .source(text: loaded.sourceText, format: loaded.format)
            )
            currentLiveAnchor = remapped.anchor
            persistCurrentAnchor(for: loaded.id)
            pendingScrollTarget = .characterOffset(remapped.utf16Offset)
        }

        let canRender = loaded.canRenderRichMarkdown && loaded.parsedDocument != nil
        if canRender {
            if !reloading, showSourceView, find.isPresented { find.recompute() }
            startRender(loaded, loadToken: token, pendingRemap: presentationMode == .richMarkdown ? priorRemap : nil)
        } else if pendingDiagram?.token == token {
            pendingDiagram = nil
            showBanner("Open a formatted note to see the diagram.", kind: .warning)
        } else if pendingLinkHeading?.token == token {
            pendingLinkHeading = nil
            showBanner("Heading navigation requires a formatted note.", kind: .warning)
        }

        if !canRender || (reloading && presentationMode != .richMarkdown) {
            scrollRequestRevision += 1
            if find.isPresented && !find.query.isEmpty { find.recompute() }
        }
        // Rich text waits for rendering and isolated HTML waits for its navigation.
        if !reloading, !canRender, !presentationMode.isIsolatedHTML {
            completeSuccessfulUserViewIfPending(for: loaded.id, token: token)
        }
        await documentReview.refresh()
    }

    /// Invoked by `ReaderContainerView` ONLY when `IsolatedHTMLPreviewController`'s active `WKNavigation`
    /// actually finishes (`didFinish`) for the matching document URL and content revision.
    /// Excludes navigation failures, stale callbacks, and non-user external reloads.
    public func handleIsolatedHTMLNavigationDidFinish(
        url: URL,
        contentRevision: String?,
        for docID: DocumentID
    ) {
        guard currentDocumentID == docID,
              let loaded = loadedDocument,
              loaded.id == docID,
              let lib = library(for: docID.libraryID),
              let receipt = pipeline.receipt,
              receipt.documentID == docID,
              receipt.token == activeLoadToken,
              receipt.shouldMarkReadOnSuccess,
              let contentRevision,
              receipt.revision == contentRevision,
              url.isFileURL,
              HTMLIsolation.isAllowedNavigation(url: url, documentURL: loaded.fileURL, libraryRootURL: lib.rootURL) else {
            return
        }
        completeSuccessfulUserViewIfPending(for: docID, token: receipt.token)
    }

    private func completeSuccessfulUserViewIfPending(for docID: DocumentID, token: UInt64) {
        guard currentDocumentID == docID, let receipt = pipeline.consumeReceipt(for: docID, token: token) else { return }

        guard receipt.shouldMarkReadOnSuccess else { return }
        recordRead(id: docID, revision: receipt.revision, sourceText: receipt.sourceText, token: token, automatic: true)
    }

    public func markCurrentDocumentRead() {
        guard let id = currentDocumentID, let loaded = loadedDocument, let revision = currentDocumentRevision else { return }
        recordRead(id: id, revision: revision, sourceText: loaded.isTruncatedExcerpt ? nil : loaded.sourceText,
                   token: activeLoadToken, automatic: false)
    }

    private func recordRead(id: DocumentID, revision: String, sourceText: String?, token: UInt64, automatic: Bool) {
        guard let reviewInboxStore else { return }
        inboxReads.task = Task { [weak self, generation = monitoringGeneration] in
            guard let self, !Task.isCancelled, self.monitoringGeneration == generation,
                  self.library(for: id.libraryID) != nil else { return }
            let isCurrent = { self.activeLoadToken == token && self.currentDocumentID == id && self.currentDocumentRevision == revision }
            // Manual actions follow the requested revision even if the reader has moved on.
            guard !automatic || isCurrent() else { return }
            // Reading a recovery prompt is not acceptance of either version.
            if automatic, self.loadedDocument?.format == .markdown {
                await self.sourceEditor.waitForDraftProbe()
                guard !Task.isCancelled, isCurrent(), !self.sourceEditor.draftAndDiskDiverged,
                      !(self.currentDocumentComparison != nil && self.sourceEditor.hasRecoverableDraft) else { return }
            }
            do {
                try await self.inboxReads.record(in: reviewInboxStore, token: token, id: id, revision: revision,
                                                 sourceText: sourceText, isCurrent: isCurrent, rescan: { libraryID in
                                                     if !self.scanningLibraryIDs.contains(libraryID) { await self.rescanForInbox(libraryID) }
                                                 }, refresh: { await self.refreshReviewInboxFromStore(affected: [id]) })
            } catch {
                if automatic { self.reportReadError(error) }
                else { self.showBanner("Could not mark “\(id.fileName)” read: \(error.localizedDescription)", kind: .warning) }
            }
        }
    }

    public func jumpFromChangesView(lineNumber: Int, utf16Offset: Int?, comparedText: String? = nil) {
        isDocumentChangesPresented = false
        guard let loaded = loadedDocument, loaded.id == currentDocumentID else { return }
        sourceEditor.cancelReaderJump()
        pendingChangeJump = nil
        guard comparedText.map({ SourceTextCodec.utf8BytesEqual(loaded.sourceText, $0) }) ?? true else {
            showBanner("The saved file changed. Reopen the comparison to jump to this change.", kind: .warning)
            return
        }

        let sourceOffset = utf16Offset ?? offsetForLine(lineNumber, in: loaded.sourceText)
        if sourceEditor.isEditing {
            sourceEditor.showSavedChange(loaded, offset: sourceOffset)
            return
        }
        // A markup hunk has no reliable DOM coordinate. Show its exact line in the source reader.
        if isViewingIsolatedHTML { _ = setShowSourceView(true) }
        if showSourceView || presentationMode.isSourceMode {
            pendingScrollTarget = .characterOffset(sourceOffset)
            scrollRequestRevision += 1
            return
        }

        guard let rendered = currentRenderedDocument(for: loaded) else {
            pendingChangeJump = (activeLoadToken, loaded.contentRevision, scrollRequestRevision, sourceOffset)
            return
        }
        applyChangeJump(sourceOffset, in: loaded, rendered: rendered)
    }

    private func applyChangeJump(_ sourceOffset: Int, in loaded: LoadedDocument, rendered: RenderedMarkdownDocument) {
        let sourceSnapshot = AnchorDocumentSnapshot.source(text: loaded.sourceText, format: loaded.format)
        let sourceContext = ReadingAnchorRemapper.captureContext(
            atUTF16Offset: sourceOffset,
            scrollFraction: 0,
            in: sourceSnapshot
        )
        let renderedSnapshot = AnchorDocumentSnapshot.renderedMarkdown(rendered)
        let remapped = ReadingAnchorRemapper.remap(
            context: sourceContext,
            from: sourceSnapshot,
            to: renderedSnapshot
        )
        pendingScrollTarget = .characterOffset(remapped.utf16Offset)
        activeHeadingID = rendered.activeHeading(atCharacterOffset: remapped.utf16Offset)?.id
        scrollRequestRevision += 1
    }

    private func offsetForLine(_ lineNumber: Int, in text: String) -> Int {
        let (lines, _) = UTF16TextUtilities.splitLines(text)
        let idx = min(max(0, lineNumber - 1), max(0, lines.count - 1))
        guard lines.indices.contains(idx) else { return 0 }
        return lines[idx].contentRange.location
    }

    public var effectiveRenderWidth: CGFloat {
        // Match the native container even when Review leaves less than 320 pt.
        min(max(120, lastReaderContentWidth), activeThemeSnapshot.typography.layoutWidth)
    }

    private var canKeepRender: Bool {
        pipeline.rendering.canKeep(.init(width: effectiveRenderWidth, theme: activeThemeSnapshot), for: loadedDocument)
    }

    public func reRenderPreservingAnchor(contentWidth: CGFloat? = nil) {
        if let contentWidth, contentWidth > 100 {
            lastReaderContentWidth = contentWidth
        }
        // Every new reader view reports its width, usually the one already in use.
        if contentWidth != nil, !isPresentingWhatsNew, canKeepRender { return }
        if isPresentingWhatsNew, let whatsNewDoc = whatsNewDocument {
            startWhatsNewRender(for: whatsNewDoc)
        }
        guard let loaded = loadedDocument, loaded.canRenderRichMarkdown, loaded.parsedDocument != nil else {
            return
        }
        let priorRemap: PendingReloadAnchorRemap?
        if !showSourceView, !sourceEditor.isEditing, currentLiveAnchor.coordinateSpace != .editor,
           let rendered = renderedDocument {
            let priorSnapshot = AnchorDocumentSnapshot.renderedMarkdown(rendered)
            let context = ReadingAnchorRemapper.captureContext(for: currentLiveAnchor, in: priorSnapshot)
            priorRemap = PendingReloadAnchorRemap(priorContext: context, priorSnapshot: priorSnapshot)
            pendingScrollTarget = .anchor(currentLiveAnchor)
        } else {
            priorRemap = nil
        }
        startRender(loaded, loadToken: activeLoadToken, pendingRemap: priorRemap)
    }

    private func startRender(_ loaded: LoadedDocument, loadToken: UInt64, pendingRemap: PendingReloadAnchorRemap?) {
        let scrollRevision = scrollRequestRevision
        let docID = currentDocumentID
        let wiki = library(for: loaded.id.libraryID).map { WikiLibrary(library: $0, source: loaded.id) }
        pipeline.render(
            loaded, selection: { [weak self] in self?.currentDocumentID },
            layout: .init(width: effectiveRenderWidth, theme: activeThemeSnapshot), wiki: wiki,
            imagesChanged: { [weak self] context in
                guard let self, currentDocumentID == context.source,
                      let live = library(for: context.library.id), WikiLibrary(library: live, source: context.source) == context,
                      !offlineLibraryIDs.contains(live.id) else { return }
                reRenderPreservingAnchor()
            }
        ) { [weak self] rendered, prior in
            guard let self else { return }
            // Width and theme changes can preserve every offset. A resolved embed can shift them.
            let keepFind = !self.showSourceView
                && self.find.hasSearchState
                && prior?.attributedString.string.utf8.elementsEqual(rendered.attributedString.string.utf8) == true
            if !self.showSourceView, !keepFind {
                self.find.clearMatches()
            }
            // Scroll targets persist across revisions. Validate a requested
            // heading only on the first completed render of that navigation.
            if let request = self.pendingLinkHeading, request.token == loadToken {
                self.pendingLinkHeading = nil
                if let heading = self.resolveLinkHeading(request.heading, in: rendered) {
                    self.seedNavigationAnchor(at: heading.range.location, in: rendered)
                    self.pendingScrollTarget = .headingID(heading.id)
                    self.activeHeadingID = heading.id
                }
            }
            if let check = self.pendingHeadingCheck, check.loadToken == loadToken {
                self.pendingHeadingCheck = nil
                let title = self.searchDestination?.matchedHeading ?? self.navigationDestination?.backlink?.indexedHeading
                let slug = loaded.readerSlug(indexed: check.slug, title: title)
                if slug != check.slug { self.pendingScrollTarget = .headingSlug(slug) }
                if let heading = rendered.heading(forSlug: slug) {
                    self.seedNavigationAnchor(at: heading.range.location, in: rendered)
                } else {
                    self.showBanner(
                        Self.missingHeadingMessage(check.slug, hasOutline: !rendered.headings.isEmpty),
                        kind: .warning
                    )
                }
            }
            let jump = self.pendingChangeJump
            self.pendingChangeJump = nil
            if !self.showSourceView {
                if let jump, jump.token == loadToken, jump.revision == loaded.contentRevision,
                   jump.scroll == self.scrollRequestRevision, !self.sourceEditor.isEditing {
                    self.searchDestination = nil
                    self.navigationDestination?.backlink = nil
                    self.applyChangeJump(jump.offset, in: loaded, rendered: rendered)
                }
                // A width/theme render can finish after a newer jump or scroll.
                // Unchanged prose keeps the exact line, including blank lines
                // and repeated text which a snippet cannot disambiguate.
                if let pendingRemap, scrollRevision == self.scrollRequestRevision,
                   !self.sourceEditor.isEditing, self.currentLiveAnchor.coordinateSpace != .editor,
                   self.currentLiveAnchor.viewport != nil, pendingRemap.priorSnapshot.text == rendered.attributedString.string {
                    self.pendingScrollTarget = .anchor(self.currentLiveAnchor)
                } else if let pendingRemap, scrollRevision == self.scrollRequestRevision,
                          !self.sourceEditor.isEditing, self.currentLiveAnchor.coordinateSpace != .editor {
                    let targetSnapshot = AnchorDocumentSnapshot.renderedMarkdown(rendered)
                    let remapped = ReadingAnchorRemapper.remap(
                        context: pendingRemap.priorContext,
                        from: pendingRemap.priorSnapshot,
                        to: targetSnapshot
                    )
                    self.currentLiveAnchor = remapped.anchor
                    if let docID {
                        self.persistCurrentAnchor(for: docID)
                    }
                    self.activeHeadingID = rendered.activeHeading(atCharacterOffset: remapped.utf16Offset)?.id
                    self.pendingScrollTarget = .characterOffset(remapped.utf16Offset)
                }
                if case .anchor(let anchor) = self.pendingScrollTarget {
                    self.restoreReadingPosition(anchor)
                }
                self.find.advanceScrollRevision(preservingFind: keepFind)
                self.revealSearchDestination(in: rendered)
            }
            if let request = self.pendingDiagram, request.token == loadToken {
                self.pendingDiagram = nil
                self.revealDiagram(request.origin, in: rendered, revision: loaded.contentRevision)
            }

            if !self.showSourceView, !keepFind, self.find.isPresented, !self.find.query.isEmpty {
                self.find.recompute()
            }
            if let docID {
                self.completeSuccessfulUserViewIfPending(for: docID, token: loadToken)
                if let loaded = self.loadedDocument, loaded.id == docID {
                    self.documentReview.handleRenderedMarkdownReady(
                        documentID: docID,
                        contentRevision: loaded.contentRevision,
                        renderedDocument: rendered
                    )
                }
            }
        }
    }

    // MARK: - Reading Anchor & Outline

    func restoreReadingPosition(_ anchor: ReadingAnchor) {
        guard !showSourceView, let loaded = loadedDocument, let rendered = pipeline.rendering.current(for: loaded) else {
            pendingScrollTarget = .anchor(anchor)
            return
        }
        let position = rendered.readingPosition(for: anchor, revision: loaded.contentRevision, source: loaded.sourceText)
        activeHeadingID = rendered.activeHeading(atCharacterOffset: position.offset)?.id
        if position.exact {
            // An exact restore doesn't report intermediate layout positions.
            // Keep the restored line for the next Back or Forward, even in the same note.
            currentLiveAnchor = anchor
            persistCurrentAnchor(for: loaded.id)
            pendingScrollTarget = .anchor(anchor)
        } else {
            pendingScrollTarget = .characterOffset(position.offset)
        }
    }

    /// Live and Source use UTF-16 source coordinates. Record a bounded snippet
    /// only for the saved revision. Draft text belongs in the recovery store.
    func reportEditorReadingPosition(characterOffset: Int, scrollFraction: Double, lineY: CGFloat? = nil) {
        guard !readingPositionUnresolved, sourceEditor.isEditing, let id = currentDocumentID,
              let sessionID = sourceEditor.session.documentID,
              sessionID == id || (renamedReadingDocument == id && loadedDocument?.id == sessionID) else { return }
        let text = sourceEditor.text as NSString
        let start = min(max(0, characterOffset), text.length)
        let range = NSRange(location: start, length: min(80, text.length - start))
        let snippet = sourceEditor.session.hasUnsavedChanges ? "" : UTF16TextUtilities.safeSubstring(in: text, range: range)
        currentLiveAnchor = ReadingAnchor(snippet: snippet, characterOffset: start, scrollFraction: scrollFraction)
        currentLiveAnchor.coordinateSpace = .editor
        if let lineY, !sourceEditor.session.hasUnsavedChanges, let revision = sourceEditor.session.baseRevision {
            currentLiveAnchor.viewport = .init(revision: revision, length: text.length, lineY: lineY)
        }
        persistCurrentAnchor(for: id)
    }

    /// The reader jumped without a scroll request, such as to the paragraph open in Live.
    /// Replace the older target, or applying saved folds or finishing a render returns to it.
    func readerDidJump(to offset: Int, lineY: CGFloat, in rendered: RenderedMarkdownDocument) {
        guard let loaded = loadedDocument, loaded.id == currentDocumentID, !sourceEditor.isEditing,
              !isPresentingWhatsNew, !showSourceView, pendingLivePreviewID != loaded.id else { return }
        // The replaced request must not leave its selection for this jump.
        if passageSelection.returningSelection?.documentID == loaded.id { passageSelection.returningSelection = nil }
        seedNavigationAnchor(at: offset, in: rendered)
        currentLiveAnchor.viewport = .init(revision: loaded.contentRevision, length: rendered.attributedString.length, lineY: lineY)
        activeHeadingID = rendered.activeHeading(atCharacterOffset: offset)?.id
        persistCurrentAnchor(for: loaded.id)
        pendingScrollTarget = .anchor(currentLiveAnchor)
    }

    public func reportReadingPosition(characterOffset: Int, scrollFraction: Double) {
        guard !readingPositionUnresolved, let docID = currentDocumentID, displayedReadingDocument == docID,
              !sourceEditor.isEditing, !isPresentingWhatsNew else { return }
        if pendingLivePreviewID == docID, currentLiveAnchor.coordinateSpace == .editor { return }
        if presentationMode == .richMarkdown, let rendered = renderedDocument {
            var anchor = rendered.makeReadingAnchor(atCharacterOffset: characterOffset, scrollFraction: scrollFraction)
            if let view = passageSelection.linkView, let layout = view.layoutManager,
               let revision = loadedDocument?.contentRevision, characterOffset >= 0 {
                let displayed = (view as? NeonInkTextView)?.reader?.projection.displayed(characterOffset) ?? characterOffset
                if displayed < (layout.textStorage?.length ?? 0) {
                    let glyph = layout.glyphIndexForCharacter(at: displayed)
                    let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                    anchor.viewport = .init(revision: revision, length: rendered.attributedString.length,
                                            lineY: line.minY + view.textContainerOrigin.y - view.visibleRect.minY)
                }
            }
            currentLiveAnchor = anchor
            activeHeadingID = rendered.activeHeading(atCharacterOffset: characterOffset)?.id
        } else if presentationMode.isSourceMode, let loaded = loadedDocument {
            let sourceSnapshot = AnchorDocumentSnapshot.source(text: loaded.sourceText, format: loaded.format)
            let anchor = sourceSnapshot.makeReadingAnchor(atUTF16Offset: characterOffset, scrollFraction: scrollFraction)
            currentLiveAnchor = anchor
        } else {
            currentLiveAnchor = ReadingAnchor(characterOffset: characterOffset, scrollFraction: scrollFraction)
        }
        persistCurrentAnchor(for: docID)
    }

    func closedFolds(for document: DocumentID) -> Set<MarkdownFoldID> {
        library(for: document.libraryID)?.documentFolds?[document.relativePath] ?? []
    }

    func saveClosedFolds(_ ids: Set<MarkdownFoldID>, for document: DocumentID) {
        guard let index = libraries.firstIndex(where: { $0.id == document.libraryID }) else { return }
        var folds = libraries[index].documentFolds ?? DocumentFolds()
        let previous = folds[document.relativePath]
        folds[document.relativePath] = ids
        guard folds[document.relativePath] != previous else { return }
        libraries[index].documentFolds = folds
        scheduleSave()
    }

    private func remapAnchorAcrossSourceModeToggle(enteringSourceMode: Bool) {
        if !find.isPresented { find.clearMatches() }
        guard let loaded = loadedDocument, let rendered = renderedDocument else { return }
        let renderedSnapshot = AnchorDocumentSnapshot.renderedMarkdown(rendered)
        let sourceSnapshot = AnchorDocumentSnapshot.source(text: loaded.sourceText, format: loaded.format)
        let remapped = enteringSourceMode
            ? ReadingAnchorRemapper.remap(anchor: currentLiveAnchor, from: renderedSnapshot, to: sourceSnapshot)
            : ReadingAnchorRemapper.remap(anchor: currentLiveAnchor, from: sourceSnapshot, to: renderedSnapshot)
        currentLiveAnchor = remapped.anchor
        if !enteringSourceMode {
            activeHeadingID = rendered.activeHeading(atCharacterOffset: remapped.utf16Offset)?.id
        }
        pendingScrollTarget = .characterOffset(remapped.utf16Offset)
        scrollRequestRevision += 1
    }

    private func finishSourceViewToggle() {
        if presentationMode.isIsolatedHTML { find.close() }
        remapAnchorAcrossSourceModeToggle(enteringSourceMode: showSourceView)
        if showSourceView, let docID = currentDocumentID {
            completeSuccessfulUserViewIfPending(for: docID, token: activeLoadToken)
        }
        if find.isPresented {
            find.recompute()
        }
    }

    @discardableResult
    public func toggleSourceView() -> Bool {
        let changed = presentationState.toggleSourceView(for: loadedDocument)
        if changed {
            finishSourceViewToggle()
        }
        return changed
    }

    @discardableResult
    public func setShowSourceView(_ showSource: Bool) -> Bool {
        let previous = showSourceView
        let accepted = presentationState.setShowSourceView(showSource, for: loadedDocument)
        if showSourceView != previous {
            finishSourceViewToggle()
        }
        return accepted
    }

    public func jumpToHeading(_ heading: OutlineHeading) {
        guard loadedDocument?.canRenderRichMarkdown == true else { return }
        cancelPendingOpen()
        if sourceEditor.isEditing {
            let headings = SourceHeadingExtractor.readerHeadings(in: sourceEditor.text, dialect: loadedDocument?.dialect ?? MarkdownDialect())
            guard let target = headings.first(where: { $0.index == heading.index && $0.title == heading.title })
                ?? headings.first(where: { $0.headingPath == heading.headingPath })
                // Titles here keep some Markdown markers, such as a backslash.
                ?? headings.first(where: { $0.index == heading.index && OutlineHeading.makeSlug(from: $0.title) == OutlineHeading.makeSlug(from: heading.title) }) else {
                showBanner("This heading has changed. Save your edits to refresh the outline.", kind: .warning)
                return
            }
            readingPositionUnresolved = false
            activeHeadingID = heading.id
            let selection = EditorSelection(location: target.utf16Range.location)
            if sourceEditor.selection == selection {
                sourceEditor.readingPosition.reveal(selection)
            } else {
                sourceEditor.selection = selection
            }
            sourceEditor.readingPosition.view?.folding?.arrive(at: selection.location)
            return
        }
        if showSourceView {
            _ = setShowSourceView(false)
        }
        readingPositionUnresolved = false
        pendingScrollTarget = .headingID(heading.id)
        activeHeadingID = heading.id
        scrollRequestRevision += 1
    }

    // MARK: - Links & History Navigation

    public func handleLinkTap(rawHref: String) {
        cancelPendingOpen()
        leaveItemContext()
        guard let docID = currentDocumentID, let lib = library(for: docID.libraryID) else { return }
        wikiTask?.cancel()
        linkFeedback.clear()
        if enqueueNoteLink(rawHref) { return }
        if let tag = TagLink.decode(rawHref) {
            isDistractionFree = false
            replaceSearchQuery("tag:\(tag)", scope: .library(docID.libraryID))
            return
        }
        linkFeedback.editorPoint = sourceEditor.readingPosition.view?.linkPoint
        if let wiki = WikiLink.decode(rawHref) {
            followWiki(wiki, source: docID, library: lib)
            return
        }
        if offlineLibraryIDs.contains(lib.id), !rawHref.hasPrefix("#"), URL(string: rawHref)?.scheme == nil {
            unavailableReference(rawHref)
            return
        }
        do {
            if let model = try STLPreviewRequest.resolve(rawHref: rawHref, from: docID) {
                if case .libraryAsset(_, let path, _) = model,
                   WikiLibrary(library: lib, source: docID).availability(path) != .local,
                   presentAttachment(MarkdownAttachment.href(for: path), source: docID, library: lib) { return }
                activeSTLPreview = model
                return
            }
        } catch {
            showBanner(error.localizedDescription, kind: .warning)
            return
        }
        if presentAttachment(rawHref, source: docID, library: lib) { return }
        let resolved = LibraryFileSystem.resolveLink(href: rawHref, from: docID, in: lib)
        switch resolved {
        case .internalAnchor(let fragment):
            followHeading(fragment)
        case .libraryDocument(let targetID, let fragment):
            guard !offlineLibraryIDs.contains(lib.id), !SearchExclusions.isExcluded(relativePath: targetID.relativePath, in: lib) else {
                unavailableReference(rawHref)
                return
            }
            openLinkedDocument(targetID, fragment: fragment)
        case .ambiguous(let candidates, let fragment):
            let available = candidates.filter { !LibraryFileSystem.isPathExcluded(relativePath: $0.relativePath, exclusions: lib.exclusions) }
            guard !available.isEmpty else {
                unavailableReference(rawHref)
                return
            }
            pendingLinkChoice = LinkChoice(source: docID, revision: currentDocumentRevision, href: rawHref,
                                           candidates: available, fragment: fragment, library: lib)
        case .external(let url):
            NSWorkspace.shared.open(url)
        case .missing:
            unavailableReference(rawHref)
        case .blocked(let reason):
            showBanner(reason, kind: .warning)
        }
    }

    public var canGoBack: Bool { noteDrafts.active != nil || !backHistory.isEmpty }
    public var canGoForward: Bool { noteDrafts.active == nil && !forwardHistory.isEmpty }

    public func goBack() {
        if noteDrafts.active != nil { returnFromDraft(); return }
        navigateHistory(.back)
    }

    public func goForward() {
        navigateHistory(.forward)
    }

    private func navigateHistory(_ direction: DocumentOpenRequest.Direction) {
        let prior = pendingOpen ?? documentDownload?.request
        let steps = prior?.direction == direction ? (prior?.steps ?? 0) + 1 : 1
        guard let entry = history.destination(direction, steps: steps) else { return }
        cancelPendingOpen()
        sourceEditor.readingPosition.flush()
        if entry.documentID == currentDocumentID, loadedDocument != nil {
            guard commitHistory(direction, entry: entry, steps: steps) else { return }
            restoreNavigation(entry)
        } else {
            startDocumentOpen(DocumentOpenRequest(id: entry.documentID, recordHistory: false, targetAnchor: entry.anchor,
                                                  navigation: entry, direction: direction, steps: steps))
        }
    }

    private func commitHistory(_ direction: DocumentOpenRequest.Direction, entry: NavigationEntry, steps: Int) -> Bool {
        history.commit(direction, entry: entry, steps: steps, current: currentDocumentID.map { navigationEntry($0) })
    }

    public func selectAdjacentDocument(offset: Int) {
        let attempted = pendingOpen ?? documentDownload?.request
        let cursor = attempted?.adjacent == true ? attempted?.id : pendingOpenID ?? currentDocumentID
        let recent = middlePane == .recentlyChanged
        let changes = recent ? recentFeed.filter { $0.files.isEmpty && $0.available } : []
        let ids = recent ? changes.map(\.documentID) : collectionRows.map(\.id)
        let index = cursor.flatMap { ids.firstIndex(of: $0) }.map { $0 + offset } ?? 0
        guard ids.indices.contains(index) else { return }
        startDocumentOpen(DocumentOpenRequest(id: ids[index], keepMiddlePane: recent, adjacent: true))
    }

    // MARK: - Find in Document

    var findActionTitle: String {
        loadedDocument?.format == .html ? "Find in HTML Source" : "Find in Document"
    }

    private func searchableReaderText() -> String? {
        guard let loaded = loadedDocument, !presentationMode.isIsolatedHTML else { return nil }
        let text: String
        if presentationMode == .richMarkdown {
            guard let rendered = currentRenderedDocument(for: loaded) else { return nil }
            text = rendered.attributedString.string
        } else {
            text = loaded.sourceText
        }

        return text
    }

    public func openFind() {
        pendingFolderFocus?.cancel()
        focusedLibraryItem = nil
        focusedCollection = nil
        if sourceEditor.isEditing {
            sourceEditor.find(.showFindPanel)
            return
        }
        if presentationMode.isIsolatedHTML, !setShowSourceView(true) { return }
        find.isPresented = true
        if !find.query.isEmpty { find.willNavigate() }
        find.recompute()
    }
}
