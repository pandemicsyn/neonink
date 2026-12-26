import AppKit
import Foundation
import MarkdownKit
import NeonInkCore
import NeonInkKit
import NeonInkLinks
import NeonInkRendering
import Observation
import SwiftUI

public struct StatusBanner: Identifiable, Equatable {
    public enum Kind: Equatable {
        case info
        case warning
    }

    public let id = UUID()
    public let kind: Kind
    public let message: String
    public let detail: String?

    public init(kind: Kind, message: String, detail: String? = nil) {
        self.kind = kind
        self.message = message
        self.detail = detail
    }
}

public struct NavigationEntry: Equatable {
    public let documentID: DocumentID
    public let anchor: ReadingAnchor?
    var mode: MarkdownWorkspaceMode?
    var revision: String?
    var selection: NSRange?
    var viewport: NSRect?
    var editorViewport: MarkdownViewport?
    struct Inspector: Equatable {
        let tab: ReaderInspectorTab
        let visible: Bool
        let filter: String
        let mentionID: String?
    }

    var inspector: Inspector?
    var backlink: BacklinkOccurrence?
    var linkHeading: NoteLink.Heading?
}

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
    public let passageSelection = PassageSelectionController()

    @ObservationIgnored lazy var documentReview = DocumentReviewController(store: self)
    @ObservationIgnored lazy var sourceEditor = AppEditorController(store: self)

    public var reviewStoreErrorMessage: String?
    public var revisionReviewStoreErrorMessage: String?

    let welcomeFlow: WelcomeFlow
    public var libraries: [LibraryRecord] = [] { didSet { creation?.validate(libraries); validateNoteLocations() } }
    private(set) var documentLocations = DocumentLocations()
    private(set) var documentCatalogRevision: UInt64 = 0
    public var documentsByLibrary: [UUID: [DocumentItem]] = [:] {
        didSet {
            if let notice = documentDownload, notice.phase != .waiting {
                let id = notice.request.id
                if documentsByLibrary[id.libraryID]?.first(where: { $0.id == id })?.isCloudOnly == false,
                   oldValue[id.libraryID]?.first(where: { $0.id == id })?.isCloudOnly == true {
                    documentDownload?.phase = .ready
                }
            }
            documentLocations.update(from: oldValue, to: documentsByLibrary)
            documentCatalogRevision &+= 1
            wikiIndexes.removeAll()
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
    public var offlineLibraryIDs: Set<UUID> = [] { didSet { validateNoteLocations() } }
    public var scanningLibraryIDs: Set<UUID> = []

    var favorites: [DocumentID: DocumentFavorite] = [:]
    var trashedFavorites: [DocumentID: DocumentFavorite] = [:]
    public var selectedSidebar: SidebarSelection = .allLibraries {
        didSet { if selectedSidebar != oldValue { leaveItemContext() } }
    }

    public var middlePane: WorkspaceMiddlePane = .documents {
        didSet {
            guard middlePane != oldValue else { return }
            leaveItemContext()
            if middlePane != .documents { noteDrafts.park() }
            if middlePane == .recentlyChanged {
                ensureRecentlyChangedFreshIfNeeded()
            } else if oldValue == .recentlyChanged {
                cancelPendingRecentlyChangedRefresh()
            }
        }
    }

    var focusFirstResultIn: UUID?
    public var listFilterQuery: String = ""
    private(set) var searchOrigin: WorkspaceMiddlePane = .documents
    @ObservationIgnored weak var itemReaderWindow: NSWindow?
    @ObservationIgnored var pendingMove: (libraryID: UUID, task: Task<LinkImpact.MoveResult, Error>)?
    var applyingItemScans: [UUID: Int] = [:]
    var pendingItemScans: [UUID: LibrarySnapshot] = [:]
    var itemFeedback = ItemFeedback()
    var focusedLibraryItem: LibraryTarget?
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
    let inboxCursor = DocumentListSelection<ReviewInboxRowItem>()
    var searchCursor: SearchCursor?
    var selectTransferredQuery = false
    var tagInventoryRevision = 0
    var queryFocusRequest = 0
    private var searchDestination: SearchResultRowItem?
    @ObservationIgnored private var resumeDestination: NavigationEntry?
    @ObservationIgnored private var pendingLivePreviewID: DocumentID?
    var showOnlyChangesSinceReading = false
    private(set) var changedSinceReading: Set<DocumentID> = []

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

    public var isRebuildingSearchIndex: Bool = false
    public var backlinksState: BacklinksPanelState = .noDocumentSelected
    public var selectedInspectorTab: ReaderInspectorTab = .outline

    public var backlinksCount: Int {
        BacklinksPresentation.groupedSources(from: backlinksState.items).count
    }

    // MARK: - M2 Review Inbox & Exclusions UI State

    public var reviewInboxFilter: ReviewInboxPresentationFilter = .defaultFilter
    public var reviewInboxScope: FullTextSearchScope = .allLibraries
    public var reviewInboxEntries: [ReviewInboxRowItem] = []
    private var reviewedReceipt: ReviewInboxRowItem?
    @ObservationIgnored private var inboxAnnouncementTask: Task<Void, Never>?

    var readerReviewReceipt: ReviewInboxRowItem? {
        guard let receipt = reviewedReceipt, receipt.documentID == currentDocumentID,
              receipt.revisionState.currentRevisionID == currentDocumentRevision else { return nil }
        return receipt
    }

    /// A row can be reviewed from its context menu or VoiceOver without opening it.
    var inboxReviewReceipt: ReviewInboxRowItem? {
        guard isReviewInboxSelected, !isDistractionFree, let receipt = reviewedReceipt,
              readerReviewReceipt == nil,
              reviewInboxScope.libraryID == nil || reviewInboxScope.libraryID == receipt.documentID.libraryID else { return nil }
        return receipt
    }

    var visibleInbox: [ReviewInboxRowItem] {
        ReviewInboxPresentation.filteredEntries(reviewInboxEntries, filter: reviewInboxFilter, scopeLibraryID: reviewInboxScope.libraryID)
    }

    var currentSubmission: ReviewInboxRowItem? {
        guard let id = currentDocumentID, loadedDocument?.id == id, let rev = currentDocumentRevision else { return nil }
        return reviewInboxEntries.first { $0.documentID == id && $0.revisionState.currentRevisionID == rev }
    }

    var recentFeed: [RecentlyChangedRowItem] {
        showOnlyChangesSinceReading ? visibleRecentlyChangedItems.filter { changedSinceReading.contains($0.id) } : visibleRecentlyChangedItems
    }

    public var reviewBaselineEstablished: Bool = false
    public var isRefreshingReviewInbox: Bool = false
    var renamingLibrary: LibraryRecord?
    var renameDraft = ""
    var libraryPendingRemoval: LibraryRecord?
    public var exclusionsEditorLibrary: LibraryRecord?
    @ObservationIgnored let diagramWindows = DiagramWindows()
    var activeSTLPreview: STLPreviewRequest?

    // MARK: - Recently Changed UI State

    public var recentlyChangedScope: FullTextSearchScope = .allLibraries {
        didSet {
            if recentlyChangedScope != oldValue {
                applyRecentlyChangedScopeFilter()
            }
        }
    }

    public private(set) var recentlyChangedItems: [RecentlyChangedRowItem] = []
    public private(set) var visibleRecentlyChangedItems: [RecentlyChangedRowItem] = []
    public private(set) var recentlyChangedDuplicateFileNames: Set<String> = []
    public private(set) var isLoadingRecentlyChanged: Bool = false
    private(set) var recentlyChangedRebuildCount: Int = 0
    @ObservationIgnored private var recentlyChangedSnapshot: RecentlyChangedSnapshot = .empty
    @ObservationIgnored private var recentlyChangedDataVersion: UInt64 = 0
    @ObservationIgnored private var recentlyChangedRefreshToken: UInt64 = 0
    @ObservationIgnored private var recentlyChangedNeedsRebuild: Bool = false
    @ObservationIgnored var recentlyChangedRefreshTask: Task<Void, Never>?
    @ObservationIgnored var recentlyChangedSyncBuildThreshold: Int = 2_000
    @ObservationIgnored var recentlyChangedBurstCoalesceDuration: Duration = .milliseconds(50)
    @ObservationIgnored var recentlyChangedAsyncBuilder: (@Sendable ([RecentlyChangedLibraryInput]) async -> RecentlyChangedSnapshot?)?

    // MARK: - M3 MCP Access & Library Sharing UI State

    @ObservationIgnored lazy var researchService = makeResearchService()
    @ObservationIgnored lazy var agentServer = AgentServerModel(store: self)
    @ObservationIgnored var lastSharedCatalog: [MCPSharedLibrarySummary] = []

    public var mcpAccessLevelsByLibrary: [UUID: MCPAccessLevel] = [:]
    public var mcpGrantStatusesByLibrary: [UUID: MCPGrantStatus] = [:]
    public var mcpAccessStoreError: MCPAccessError?
    public var mcpAccessStoreErrorMessage: String?
    public var sharingEditorLibrary: LibraryRecord?

    public var canResetMCPAccessGrants: Bool {
        mcpAccessStoreError == .invalidGrantState
    }

    public var reviewInboxCounts: ReviewInboxPresentationCounts {
        ReviewInboxPresentation.counts(for: reviewInboxEntries)
    }

    public var searchLibraryOptions: [SearchLibraryOption] {
        libraries.map { SearchLibraryOption(id: $0.id, displayName: libraryLabel(for: $0.id), isOffline: offlineLibraryIDs.contains($0.id)) }
    }

    // MARK: - Reader & Changes Comparison State

    public var currentDocumentID: DocumentID? {
        didSet {
            if currentDocumentID != oldValue {
                if newNoteTitle?.id != currentDocumentID { newNoteTitle = nil }
                wikiTask?.cancel()
                linkFeedback.clear()
                if let currentDocumentID, let target = focusedLibraryItem, !target.folder, target.id != currentDocumentID { invalidateItemFocus() }
                backlinkNavigation.reset()
                pendingLinkChoice = nil
                dismissedChangeRevision = nil
            }
        }
    }

    public var currentDocumentRevision: String?
    public var currentDocumentReviewState: ReviewDocumentState?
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
        set { loadedDocumentComparison = newValue }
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
        didSet {
            if oldValue?.id != loadedDocument?.id || oldValue?.contentRevision != loadedDocument?.contentRevision {
                clearFindMatches()
            }
        }
    }

    public private(set) var renderedDocument: RenderedMarkdownDocument? { didSet { linkFeedback.clear() } }
    public private(set) var renderedDocumentBinding: RenderedDocumentBinding?
    public var isLoadingDocument: Bool = false
    public var isRenderingDocument: Bool = false

    public func currentRenderedDocument(for loaded: LoadedDocument) -> RenderedMarkdownDocument? {
        guard let rendered = renderedDocument,
              let binding = renderedDocumentBinding,
              binding.matches(
                  documentID: loaded.id,
                  contentRevision: loaded.contentRevision,
                  renderedDocument: rendered
              ) else {
            return nil
        }
        return rendered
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
                pendingScrollTarget = .anchor(anchor)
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
    var chooseFolderAfterQuickOpen = false
    var showsKeyboardHelp = false
    var showsVaultImport = false
    var showsBearImport = false
    var vaultFolderReveal: DocumentID?
    var requestsPrivacySettings = false

    func quickOpen() {
        guard collectDraft == nil else { return }
        isQuickOpenPresented = true
    }

    var isAppearanceSettingsVisible = false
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
    @ObservationIgnored var whatsNewSourceURLProvider: () -> URL? = {
        WhatsNewReleaseNotes.resolveSourceURL()
    }

    @ObservationIgnored var whatsNewRenderTask: Task<Void, Never>?
    @ObservationIgnored var whatsNewContentWidth: CGFloat?
    @ObservationIgnored var activeWhatsNewRenderToken: UInt64 = 0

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

    public var isFindPresented: Bool = false
    public var findQuery: String = ""
    public var findCaseSensitive: Bool = false
    private(set) var findTask: Task<Void, Never>?
    var canNavigateFind: Bool { findTask != nil || !findMatches.isEmpty }
    @ObservationIgnored private var pendingFindSteps = 0
    @ObservationIgnored private var findScrollRevision: Int?
    @ObservationIgnored private var findTargetRevision: Int?
    @ObservationIgnored var runReaderFind: @Sendable (ReaderFind) async -> [NSRange] = { await $0.backgroundMatches() }
    public private(set) var findMatches: [NSRange] = []
    public private(set) var currentFindMatchIndex: Int = 0

    public var activeHeadingID: String?
    public var pendingScrollTarget: ScrollTarget?
    public var statusBanner: StatusBanner?

    public var backHistory: [NavigationEntry] = []
    public var forwardHistory: [NavigationEntry] = []

    public var appearance: AppearancePreferences = .default
    public var systemColorScheme: ThemeAppearance = .light
    public var livePreviewOverride: ResolvedThemeSnapshot?

    /// Latest measured width of the reader text container (clamped to the active layout width).
    public var lastReaderContentWidth: CGFloat = 720

    public var scrollRequestRevision: Int = 0
    /// Changes only when replacing the result set. Navigation observes the index separately.
    public private(set) var findRevision: Int = 0
    /// Belongs to the match set, so cycling a single result keeps its styling.
    private(set) var isBacklinkHighlight = false

    private struct RenderLayout: Equatable {
        let width: CGFloat
        let theme: ResolvedThemeSnapshot
    }

    @ObservationIgnored private var activeRenderLayout: RenderLayout?
    @ObservationIgnored private var renderedLayout: RenderLayout?

    public struct RenderedDocumentBinding: Equatable, Sendable {
        public let documentID: DocumentID
        public let contentRevision: String
        public let attributedStringID: ObjectIdentifier

        public init(
            documentID: DocumentID,
            contentRevision: String,
            attributedStringID: ObjectIdentifier
        ) {
            self.documentID = documentID
            self.contentRevision = contentRevision
            self.attributedStringID = attributedStringID
        }

        public func matches(
            documentID: DocumentID?,
            contentRevision: String?,
            renderedDocument: RenderedMarkdownDocument
        ) -> Bool {
            self.documentID == documentID
                && self.contentRevision == contentRevision
                && attributedStringID == ObjectIdentifier(renderedDocument.attributedString)
        }
    }

    public enum ScrollTarget: Equatable {
        case anchor(ReadingAnchor)
        case characterOffset(Int)
        case headingSlug(String)
        case diagram(String)
        case range(NSRange)
    }

    private struct PendingViewReceipt {
        let token: UInt64
        let documentID: DocumentID
        let revision: String
        let sourceText: String?
        let shouldMarkReadOnSuccess: Bool
    }

    private struct DeferredReadReceipt {
        let token: UInt64
        var documentID: DocumentID
        let revision: String
        let sourceText: String?
        let rejectedStoreRevision: String?
        var hasObservedStaleSnapshot: Bool = false
    }

    private struct PendingReloadAnchorRemap {
        let priorContext: ReadingAnchorContext
        let priorSnapshot: AnchorDocumentSnapshot
    }

    var libraryBaselines: [UUID: LibraryBaseline] = [:]
    @ObservationIgnored private var snapshotWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    var latestSnapshotsByLibrary: [UUID: LibrarySnapshot] = [:]
    private var activeLoadToken: UInt64 = 0
    private var pendingLinkHeading: (token: UInt64, heading: NoteLink.Heading)?
    private var pendingHeadingCheck: (loadToken: UInt64, slug: String)?
    private var activeRenderToken: UInt64 = 0
    var reviewInboxRefreshToken: UInt64 = 0
    private var pendingViewReceipt: PendingViewReceipt?
    private var deferredReadReceipt: DeferredReadReceipt?

    var hasPendingViewReceipt: Bool { pendingViewReceipt != nil }
    var hasDeferredReadReceipt: Bool { deferredReadReceipt != nil }

    private let searchSession: SearchSessionController
    var pendingFullSearchResyncLibraryIDs: Set<UUID> = []

    private var didLoadAuthoritativeStateOnLaunch: Bool = false
    var monitoringGeneration: UInt64 = 0
    private var monitorEventsTask: Task<Void, Never>?
    private var monitoringReadyTask: Task<Void, Never>?
    static let maxMCPCatchUpRescanAttemptsPerRequest = 1

    var mcpReviewQueueMonitorTask: Task<Void, Never>?
    var mcpRescanScheduledLibraryIDs: Set<UUID> = []
    var mcpRescanTasks: [UUID: Task<Void, Never>] = [:]
    var mcpCatchUpRescanAttemptsByLibrary: [UUID: [String: Int]] = [:]
    var humanSaveRescanTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var humanSavePendingDirtyPaths: [UUID: Set<String>] = [:]
    @ObservationIgnored var blockedMismatchedRootByLibrary: [UUID: M4BlockedRootState] = [:]
    @ObservationIgnored var cleanReplacementResetState: [UUID: M4CleanReplacementResetStage] = [:]
    @ObservationIgnored var cleanReplacementResetTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var blockedStopMonitoringTasks: [UUID: Task<Void, Never>] = [:]
    var restoreOnLaunchTask: Task<Void, Never>?
    var refreshReviewInboxTask: Task<Void, Never>?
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
    private var documentLoadTask: Task<Void, Never>?
    var loadTask: Task<Void, Never>? { openPreflightTask ?? documentLoadTask }
    private var readerImages: WikiImages?
    var renderTask: Task<Void, Never>?
    var markReadTask: Task<Void, Never>?
    private var bannerDismissTask: Task<Void, Never>?
    private var persistTask: Task<Void, Never>?
    var currentLiveAnchor: ReadingAnchor = ReadingAnchor()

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
        noteDrafts = NoteDrafts(state: persistence.fileURL)
        self.persistence = persistence
        self.changeMonitor = changeMonitor
        let resolvedAccessStore = mcpAccessStore ?? MCPAccessStore(stateURL: persistence.fileURL)
        self.mcpAccessStore = resolvedAccessStore
        self.mcpReviewQueue = MCPReviewQueue(stateURL: resolvedAccessStore.stateURL)
        self.privateNoteStore = PrivateNoteStore(stateURL: persistence.fileURL)
        self.sharedCommentStore = SharedCommentStore(stateURL: persistence.fileURL)
        self.editorDraftStore = EditorDraftStore(stateURL: persistence.fileURL)
        // Library cleanup prunes unknown IDs, so standalone drafts have their own directory.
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
                self.reviewStoreErrorMessage = "Could not open durable review store: \(error.localizedDescription)"
            }
        }

        let loadResult = persistence.loadResult()
        let snapshot: AppStateSnapshot
        switch loadResult {
        case .loaded(let decoded):
            snapshot = decoded
            self.didLoadAuthoritativeStateOnLaunch = true
        case .missing, .invalid:
            snapshot = persistence.load()
            self.didLoadAuthoritativeStateOnLaunch = false
        }
        // A pre-tour snapshot belongs to a returning user, even with no folders left.
        self.welcomeFlow = WelcomeFlow(
            isComplete: !snapshot.libraries.isEmpty || (snapshot.welcomeCompleted ?? (loadResult != .missing))
        )
        self.libraries = snapshot.libraries
        self.selectedSidebar = snapshot.selectedSidebar
        self.favorites = snapshot.favorites
        self.currentDocumentID = snapshot.currentDocument
        if let id = snapshot.currentDocument, let mode = snapshot.currentMarkdownMode.flatMap(MarkdownWorkspaceMode.init(rawValue:)) {
            resumeDestination = NavigationEntry(documentID: id, anchor: nil, mode: mode)
        }
        self.appearance = snapshot.appearance
        if let value = snapshot.pinnedInspector, let tab = ReaderInspectorTab(rawValue: value) {
            self.pinnedInspector = tab
            self.selectedInspectorTab = tab
            self.showOutline = true
        }
        self.libraryBaselines = snapshot.libraryBaselines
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
        self.systemColorScheme = Self.detectSystemAppearance()
        welcomeFlow.onComplete = { [weak self] in self?.saveImmediately() }
        configureSearchSessionCallbacks()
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

    // MARK: - Active Theme Resolution

    public var effectiveAppearance: ThemeAppearance {
        if let livePreviewOverride {
            return livePreviewOverride.theme.appearance
        }
        switch appearance.mode {
        case .system: return systemColorScheme
        case .light: return .light
        case .dark: return .dark
        }
    }

    public var activeThemeSnapshot: ResolvedThemeSnapshot {
        if let livePreviewOverride {
            return livePreviewOverride
        }
        return appearance.snapshot(for: effectiveAppearance)
    }

    public var activeColors: ThemePaletteColors {
        activeThemeSnapshot.colors
    }

    /// Keep native controls and rendered content on the same resolved appearance.
    public var preferredSwiftUIColorScheme: ColorScheme {
        effectiveAppearance == .dark ? .dark : .light
    }

    // MARK: - Launch, Monitoring & Persistence

    private func recordRevisionOpenFailure(_ error: Error) {
        CrashReporting.record(error, operation: "revision_review_store.open")
        revisionReviewStoreErrorMessage = "Could not open durable revision review store: \(error.localizedDescription)"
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
        let savedBaselines = libraryBaselines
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
            if let reviewStoreErrorMessage = self.reviewStoreErrorMessage,
               let revisionReviewStoreErrorMessage = self.revisionReviewStoreErrorMessage {
                self.showBanner("\(reviewStoreErrorMessage) \(revisionReviewStoreErrorMessage)", kind: .warning)
            } else if let reviewStoreErrorMessage = self.reviewStoreErrorMessage {
                self.showBanner(reviewStoreErrorMessage, kind: .warning)
            } else if let revisionReviewStoreErrorMessage = self.revisionReviewStoreErrorMessage {
                self.showBanner(revisionReviewStoreErrorMessage, kind: .warning)
            }

            // Prune durable review state and MCP review queue entries for removed libraries ONLY
            // when `state.json` was authoritatively loaded on launch and remains valid on disk.
            // Union in-memory and persisted IDs so offline libraries or stale state are never purged.
            // Checking the index reads all of it. Search waits for that, the sidebar does not.
            async let searchOpened: Void = self.openSearchOnLaunch(generation: generation)
            if self.didLoadAuthoritativeStateOnLaunch, let saved = self.persistence.registeredLibraries() {
                let keepIDs = Set(self.libraries.map(\.id)).union(saved.map(\.id))
                if let reviewInboxStore = self.reviewInboxStore {
                    do {
                        _ = try await reviewInboxStore.pruneLibraries(keeping: keepIDs)
                    } catch {
                        guard !Task.isCancelled, self.monitoringGeneration == generation else { return }
                        let message = "Some Inbox records for removed libraries may still be on this Mac. \(error.localizedDescription)"
                        self.reviewStoreErrorMessage = message
                        self.showBanner(message, kind: .warning)
                    }
                }
                guard !Task.isCancelled, self.monitoringGeneration == generation else { return }
                let queue = self.mcpReviewQueue
                await Task.detached(priority: .utility) {
                    try? queue.pruneLibraries(keeping: keepIDs)
                }.value
                guard !Task.isCancelled, self.monitoringGeneration == generation else { return }
                await self.pruneM4Stores(keeping: keepIDs, generation: generation)
                guard !Task.isCancelled, self.monitoringGeneration == generation else { return }
            }

            await self.refreshReviewInboxFromStore()
            guard !Task.isCancelled, self.monitoringGeneration == generation else { return }

            await self.captureMissingLibraryRootIdentitiesInMemoryAsync(generation: generation)
            guard !Task.isCancelled, self.monitoringGeneration == generation else { return }

            await monitoringReady.value
            guard !Task.isCancelled, self.monitoringGeneration == generation else { return }

            let activeLibraries = libsToMonitor.compactMap { self.library(for: $0.id) }
            let activeBaselines = Dictionary(
                uniqueKeysWithValues: activeLibraries.compactMap { lib in
                    (self.libraryBaselines[lib.id] ?? savedBaselines[lib.id]).map { (lib.id, $0) }
                }
            )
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
        noteDrafts.flush()
        monitoringGeneration &+= 1
        cancelPendingOpen()
        documentLoadTask?.cancel()
        isLoadingDocument = false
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
        cancelPendingRecentlyChangedRefresh()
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
        let streamTask = Task<AsyncStream<LibraryChangeEvent>, Never> {
            await monitor.events()
        }
        let readyTask = Task<Void, Never> {
            await withTaskCancellationHandler {
                _ = await streamTask.value
            } onCancel: {
                streamTask.cancel()
            }
        }
        monitoringReadyTask = readyTask
        monitorEventsTask = Task { [weak self] in
            let stream = await streamTask.value
            guard !Task.isCancelled else { return }
            for await event in stream {
                guard !Task.isCancelled, let self else { break }
                await self.handleLibraryChangeEvent(event)
            }
        }
        return readyTask
    }

    private func handleLibraryChangeEvent(_ event: LibraryChangeEvent) async {
        switch event {
        case .baseline(let snapshot):
            await applySuccessfulSnapshot(
                snapshot,
                reconciliation: nil,
                isInitialBaseline: true
            )

        case .coldStart(let snapshot, let reconciliation):
            // The SQLite cache may have been deleted while the durable baseline survived.
            pendingFullSearchResyncLibraryIDs.insert(snapshot.libraryID)
            await applySuccessfulSnapshot(
                snapshot,
                reconciliation: reconciliation,
                isInitialBaseline: false
            )

        case .updated(let snapshot, let reconciliation):
            await applySuccessfulSnapshot(
                snapshot,
                reconciliation: reconciliation,
                isInitialBaseline: false
            )

        case .unavailable(let libraryID, let error):
            guard let targetLibrary = library(for: libraryID) else { return }
            scanningLibraryIDs.remove(libraryID)
            offlineLibraryIDs.insert(libraryID)
            libraryStateDidChange(libraryID)
            invalidateRecentlyChangedItems(purgeStaleCache: true)
            reviewInboxRefreshToken &+= 1
            reviewInboxEntries.removeAll { $0.documentID.libraryID == libraryID }
            if libraries.allSatisfy({ offlineLibraryIDs.contains($0.id) }) {
                reviewBaselineEstablished = false
            }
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
            if isSearchSelected && !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                executeSearchNow()
            }
            if currentDocumentID?.libraryID == libraryID {
                refreshBacklinksForCurrentDocument()
            }
            refreshMCPAccessState()

        case .stopped(let libraryID):
            scanningLibraryIDs.remove(libraryID)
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
        if let existing = currentDocumentID, loadedDocument?.id == existing {
            persistCurrentAnchor(for: existing)
        }
        sourceEditor.documentWillChange()
        documentReview.reset()
        activeLoadToken &+= 1
        activeRenderToken &+= 1
        dismissedChangeRevision = nil
        pendingViewReceipt = nil
        deferredReadReceipt = nil
        documentLoadTask?.cancel()
        renderTask?.cancel()
        isLoadingDocument = false
        isRenderingDocument = false
        currentDocumentRevision = nil
        currentDocumentReviewState = nil
        currentDocumentComparison = nil
        isDocumentChangesPresented = false
        loadedDocument = nil
        clearRenderedDocument()
        activeHeadingID = nil
        presentationState.reset()
        clearFindMatches()
    }

    func applySuccessfulSnapshot(
        _ snapshot: LibrarySnapshot,
        reconciliation: LibraryReconciliation?,
        isInitialBaseline: Bool
    ) async {
        let generation = monitoringGeneration
        let libraryID = snapshot.libraryID
        guard !Task.isCancelled, let registered = library(for: libraryID) else { return }
        // Each reconciliation builds on its predecessor. Preserve arrival order
        // even if two monitor subscriptions overlap during a restart.
        if snapshotWaiters[libraryID] != nil {
            await withCheckedContinuation { snapshotWaiters[libraryID]?.append($0) }
        } else {
            snapshotWaiters[libraryID] = []
        }
        defer {
            if snapshotWaiters[libraryID]?.isEmpty == true {
                snapshotWaiters[libraryID] = nil
            } else {
                snapshotWaiters[libraryID]?.removeFirst().resume()
            }
        }
        guard !Task.isCancelled, monitoringGeneration == generation else { return }
        await revisionOpenTask?.value
        // FSEvents can see an early repair while a folder move is still
        // repairing other notes. Register the open note's receipt first.
        if let pendingMove, pendingMove.libraryID == snapshot.libraryID {
            _ = await pendingMove.task.result
        }
        guard !Task.isCancelled, monitoringGeneration == generation else { return }
        guard let current = library(for: libraryID), current.rootPath == registered.rootPath,
              snapshot.scannedRootIdentity != nil || current.rootIdentity == registered.rootIdentity else { return }

        let canonicalLibraryRoot = LibraryFileSystem.canonicalDirectoryURL(for: current.rootURL)
        let canonicalSnapshotRoot = LibraryFileSystem.canonicalDirectoryURL(
            for: URL(fileURLWithPath: snapshot.rootPath, isDirectory: true)
        )
        guard canonicalSnapshotRoot.path == canonicalLibraryRoot.path else {
            return
        }

        let wasOffline = offlineLibraryIDs.contains(libraryID)
        guard case .allowed(let didReplaceRoot) = await applyRootGuardAsync(
            for: libraryID,
            context: .automaticSnapshot,
            restartMonitorOnCleanReplacement: false,
            showMissingBanner: false,
            scannedRootIdentity: snapshot.scannedRootIdentity
        ) else {
            return
        }

        guard let bound = library(for: libraryID), bound.rootPath == registered.rootPath,
              let identity = bound.rootIdentity else { return }
        if cleanReplacementResetState[libraryID] == .needsReviewResetAndBaseline {
            await cleanReplacementResetTasks[libraryID]?.value
        }

        func registrationIsCurrent() -> Bool {
            guard !Task.isCancelled, monitoringGeneration == generation,
                  let live = library(for: libraryID), live.rootPath == bound.rootPath,
                  live.rootIdentity == identity, blockedMismatchedRootByLibrary[libraryID] == nil,
                  cleanReplacementResetState[libraryID] != .needsReviewResetAndBaseline else { return false }
            // Synthetic snapshots have no pinned identity to prove they belong
            // to a replacement. Leave its baseline for a verified scan.
            return snapshot.scannedRootIdentity != nil || (!didReplaceRoot && cleanReplacementResetState[libraryID] == nil)
        }

        guard registrationIsCurrent() else { return }
        let previousTree = folderTreesByLibrary[libraryID]
        let projection = await LibrarySnapshotProjection.prepare(
            snapshot,
            reconciliation: reconciliation,
            includeReview: reviewInboxStore != nil,
            previousItems: previousTree == nil ? nil : documentsByLibrary[libraryID],
            previousFolders: latestSnapshotsByLibrary[libraryID]?.folders
        )
        guard registrationIsCurrent() else { return }
        // The directory itself can change during preparation without a callback.
        let live = await Task.detached(priority: .userInitiated) {
            LibraryRootIdentity.capture(at: bound.rootURL)
        }.value
        guard registrationIsCurrent(), let live, identity.matches(live),
              snapshot.scannedRootIdentity == nil || snapshot.scannedRootIdentity == live.filesystemIdentity,
              let libIndex = libraries.firstIndex(where: { $0.id == libraryID }) else { return }

        let liveCanonicalLibraryRoot = LibraryFileSystem.canonicalDirectoryURL(for: libraries[libIndex].rootURL)
        guard canonicalSnapshotRoot.path == liveCanonicalLibraryRoot.path else {
            return
        }

        let hadPendingCleanReplacement = cleanReplacementResetState.removeValue(forKey: libraryID) != nil
        let treatAsCleanReplacement = didReplaceRoot || hadPendingCleanReplacement
        let effectiveReconciliation: LibraryReconciliation? = treatAsCleanReplacement ? nil : reconciliation
        let effectiveIsInitialBaseline = treatAsCleanReplacement ? true : isInitialBaseline
        let activeExclusions = libraries[libIndex].exclusions

        scanningLibraryIDs.remove(libraryID)
        offlineLibraryIDs.remove(libraryID)
        let previousFolders = latestSnapshotsByLibrary[libraryID]?.folders
        reconcileFavorites(snapshot, library: libraries[libIndex], renamed: effectiveReconciliation?.renamed ?? [:])
        latestSnapshotsByLibrary[libraryID] = snapshot
        applyingItemScans[libraryID, default: 0] += 1
        defer {
            applyingItemScans[libraryID, default: 1] -= 1
            if let pending = pendingItemScans[libraryID],
               snapshot.capturedAt >= pending.capturedAt || snapshot.hasSameItemInventory(as: pending) {
                pendingItemScans[libraryID] = nil
            }
            finishItemFeedback(libraryID)
        }

        // A replacement can clear this scan during store reconciliation.
        let publishedRoot = libraries[libIndex].rootIdentity
        func snapshotRootIsCurrent() -> Bool {
            guard !Task.isCancelled, monitoringGeneration == generation,
                  let current = library(for: libraryID), current.rootPath == registered.rootPath,
                  current.rootIdentity == publishedRoot,
                  let latest = latestSnapshotsByLibrary[libraryID] else { return false }
            return latest.scannedRootIdentity == snapshot.scannedRootIdentity
        }

        let items = projection.items
        documentsByLibrary[libraryID] = items
        if let tree = projection.replacementTree {
            folderTreesByLibrary[libraryID] = tree
        } else if folderTreesByLibrary[libraryID] == nil {
            // A temporary block can clear the cache before the same root is verified again.
            folderTreesByLibrary[libraryID] = previousTree
        }
        if case .folder(libraryID, let path) = selectedSidebar,
           previousFolders?.contains(path) != false, !snapshot.folders.contains(path),
           !items.contains(where: { WorkspaceDocumentList.matchesFolderPrefix(path + "/", path: $0.relativePath) }) {
            reconcileSidebar(.library(libraryID))
        }
        invalidateRecentlyChangedItems(purgeStaleCache: false)

        // Persist updated LibraryBaseline outside user libraries for cold-start reconciliation.
        libraryBaselines[libraryID] = projection.baseline

        // Carry over reading anchors, last document, and navigation history across unambiguous renames.
        var activeDocumentRenamedTo: DocumentID?
        let namingOpenNote = newNoteTitle?.submitting == true && newNoteTitle?.id == currentDocumentID
        if let reconciliation = effectiveReconciliation, !reconciliation.renamed.isEmpty {
            let carryover = LibraryRenameAnchorCarryover.carryOver(
                readingPositions: libraries[libIndex].readingPositions,
                lastDocumentPath: libraries[libIndex].lastDocumentPath,
                renamed: reconciliation.renamed,
                libraryID: libraryID
            )
            if carryover.changed {
                libraries[libIndex].readingPositions = carryover.readingPositions
                libraries[libIndex].lastDocumentPath = carryover.lastDocumentPath
            }

            backHistory = backHistory.map { entry in
                NavigationEntry(
                    documentID: LibraryRenameAnchorCarryover.remapDocumentID(
                        entry.documentID,
                        renamed: reconciliation.renamed
                    ) ?? entry.documentID,
                    anchor: entry.anchor, mode: entry.mode, revision: entry.revision, selection: entry.selection, viewport: entry.viewport,
                    editorViewport: entry.editorViewport, inspector: entry.inspector
                )
            }
            forwardHistory = forwardHistory.map { entry in
                NavigationEntry(
                    documentID: LibraryRenameAnchorCarryover.remapDocumentID(
                        entry.documentID,
                        renamed: reconciliation.renamed
                    ) ?? entry.documentID,
                    anchor: entry.anchor, mode: entry.mode, revision: entry.revision, selection: entry.selection, viewport: entry.viewport,
                    editorViewport: entry.editorViewport, inspector: entry.inspector
                )
            }

            if let current = currentDocumentID,
               let renamedTarget = reconciliation.renamed[current],
               renamedTarget != current {
                currentDocumentID = renamedTarget
                activeDocumentRenamedTo = renamedTarget
                if var deferred = deferredReadReceipt, deferred.documentID == current {
                    if snapshot.documents[renamedTarget]?.revision == deferred.revision {
                        deferred.documentID = renamedTarget
                        deferredReadReceipt = deferred
                    } else {
                        deferredReadReceipt = nil
                    }
                }
                if let existingComparison = loadedDocumentComparison,
                   existingComparison.documentID == current {
                    currentDocumentComparison = DocumentChangeComparisonContext(
                        documentID: renamedTarget,
                        title: snapshot.documents[renamedTarget]?.item.title ?? existingComparison.title,
                        relativePath: renamedTarget.relativePath,
                        format: renamedTarget.format,
                        priorRevision: existingComparison.priorRevision,
                        currentRevision: existingComparison.currentRevision,
                        priorText: existingComparison.priorText,
                        currentText: existingComparison.currentText,
                        priorCapturedAt: existingComparison.priorCapturedAt,
                        unavailableReason: existingComparison.unavailableReason,
                        detectedWhileOpen: existingComparison.detectedWhileOpen
                    )
                }
            }
        }

        scheduleSave()
        refreshMCPAccessState()

        // Reconcile the successful watcher snapshot into the durable ReviewInboxStore.
        var reviewSummary: ReviewReconcileSummary?
        if let reviewInboxStore, let reviewSnapshot = projection.review?.snapshot(
            cleanReplacement: treatAsCleanReplacement, activeExclusions: activeExclusions
        ) {
            do {
                reviewSummary = try await reviewInboxStore.reconcile(reviewSnapshot)
                if reviewStoreErrorMessage != nil {
                    reviewStoreErrorMessage = nil
                }
            } catch {
                CrashReporting.record(error, operation: "review_store.reconcile")
                let message = "Could not update Inbox state: \(error.localizedDescription)"
                reviewStoreErrorMessage = message
                showBanner(message, kind: .warning)
            }
        }

        guard snapshotRootIsCurrent() else {
            return
        }

        let didMutateM4Stores = await reconcileM4Stores(
            for: snapshot,
            reconciliation: effectiveReconciliation,
            reviewSummary: reviewSummary,
            isInitialBaseline: effectiveIsInitialBaseline,
            activeExclusions: activeExclusions,
            generation: generation
        )

        guard snapshotRootIsCurrent() else {
            return
        }

        if wasOffline
            || treatAsCleanReplacement
            || effectiveIsInitialBaseline
            || effectiveReconciliation == nil
            || (effectiveReconciliation?.hasChanges ?? false)
            || didMutateM4Stores {
            libraryStateDidChange(libraryID)
        }

        // Consume any pending durable MCP review requests now that this library's snapshot is reconciled.
        mcpRescanScheduledLibraryIDs.remove(libraryID)
        _ = await consumePendingMCPReviewRequests(forLibraryID: libraryID)
        guard snapshotRootIsCurrent() else { return }

        if reviewSummary != nil, !pendingEditorSaves.isEmpty {
            await acknowledgeEditorSaves(in: snapshot)
            guard snapshotRootIsCurrent() else { return }
        }

        // Replay an exact-revision deferred read receipt once the reconciled snapshot contains that revision.
        if let activeDocID = currentDocumentID,
           activeDocID.libraryID == libraryID,
           var deferred = deferredReadReceipt {
            if deferred.token != activeLoadToken
                || deferred.documentID != activeDocID
                || currentDocumentRevision != deferred.revision {
                deferredReadReceipt = nil
            } else if let snapshotRevision = snapshot.documents[activeDocID]?.revision {
                if snapshotRevision == deferred.revision {
                    deferredReadReceipt = nil
                    if let reviewInboxStore {
                        do {
                            _ = try await reviewInboxStore.markRead(
                                documentID: activeDocID,
                                expectedRevision: deferred.revision,
                                sourceText: deferred.sourceText
                            )
                        } catch {
                            CrashReporting.record(error, operation: "review_store.mark_read")
                            let message = "Could not record read state: \(error.localizedDescription)"
                            reviewStoreErrorMessage = message
                            showBanner(message, kind: .warning)
                        }
                    }
                } else if let rejectedStoreRevision = deferred.rejectedStoreRevision,
                          snapshotRevision == rejectedStoreRevision,
                          !deferred.hasObservedStaleSnapshot {
                    deferred.hasObservedStaleSnapshot = true
                    deferredReadReceipt = deferred
                    Task { [weak self] in
                        guard let self, self.library(for: libraryID) != nil else { return }
                        _ = await self.changeMonitor.rescan(libraryID: libraryID, forceFullHash: false)
                    }
                } else {
                    deferredReadReceipt = nil
                }
            } else {
                deferredReadReceipt = nil
            }
        }

        // Synchronize the disposable SQLite FTS5 search & backlinks index off the main thread.
        // The review-store await above can interleave with removal or reordering.
        guard snapshotRootIsCurrent(), let currentLibrary = library(for: libraryID) else { return }
        scheduleSearchSync(
            for: currentLibrary, snapshot: snapshot, reconciliation: effectiveReconciliation, initialBaseline: effectiveIsInitialBaseline
        )

        await refreshReviewInboxFromStore()
        guard snapshotRootIsCurrent() else { return }

        // Handle active open document updates (external edits, renames, or deletions).
        if let activeDocID = currentDocumentID, activeDocID.libraryID == libraryID {
            await refreshCurrentDocumentReviewState(for: activeDocID)
            guard snapshotRootIsCurrent() else { return }
            let renamedActiveTarget: DocumentID? = (activeDocumentRenamedTo == activeDocID) ? activeDocumentRenamedTo : nil
            let needsLoadedRefresh = (loadedDocument == nil)
                || (loadedDocument?.id != activeDocID)
                || (loadedDocument?.format != activeDocID.format)
            var triggeredReload = false

            if let reconciliation = effectiveReconciliation {
                if reconciliation.removed.contains(activeDocID) {
                    showBanner("“\(activeDocID.fileName)” is no longer in this library. Check the folder and its exclusions.", kind: .warning)
                } else if reconciliation.modified.contains(activeDocID) {
                    let expectedRevision = snapshot.documents[activeDocID]?.revision
                    if expectedRevision != currentDocumentRevision || needsLoadedRefresh {
                        triggeredReload = true
                        reloadCurrentDocumentPreservingAnchor(
                            for: activeDocID,
                            expectedRevision: expectedRevision,
                            skipEntryRootGuard: true
                        )
                    }
                    if let renamedTarget = renamedActiveTarget {
                        showBanner("Document renamed to “\(renamedTarget.relativePath)” and updated on disk.", kind: .info)
                    }
                } else if let renamedTarget = renamedActiveTarget {
                    if needsLoadedRefresh, !snapshot.isAwaitingContent(renamedTarget) {
                        triggeredReload = true
                        reloadCurrentDocumentPreservingAnchor(
                            for: renamedTarget,
                            expectedRevision: snapshot.documents[renamedTarget]?.revision,
                            skipEntryRootGuard: true
                        )
                    }
                    if !namingOpenNote {
                        showBanner("Document renamed to “\(renamedTarget.relativePath)”.", kind: .info)
                    }
                }
            } else if !effectiveIsInitialBaseline,
                      let expectedRevision = snapshot.documents[activeDocID]?.revision,
                      expectedRevision != currentDocumentRevision,
                      loadedDocument != nil {
                triggeredReload = true
                reloadCurrentDocumentPreservingAnchor(
                    for: activeDocID,
                    expectedRevision: expectedRevision,
                    skipEntryRootGuard: true
                )
            }

            if !triggeredReload,
               renamedActiveTarget != nil || (didMutateM4Stores && reviewInboxStore == nil) {
                await documentReview.refresh()
            }
        }
    }

    private var currentMarkdownMode: MarkdownWorkspaceMode? {
        guard let id = currentDocumentID else { return nil }
        guard let loadedDocument else {
            let destination = navigationDestination ?? resumeDestination
            return destination?.documentID == id ? destination?.mode : nil
        }
        guard loadedDocument.id == id, loadedDocument.format == .markdown else { return nil }
        if !sourceEditor.isEditing, pendingLivePreviewID == id {
            return navigationDestination?.mode ?? .live
        }
        return sourceEditor.resumeMode
    }

    func persistStateSnapshot(
        libraries: [LibraryRecord],
        selectedSidebar: SidebarSelection,
        currentDocument: DocumentID?,
        libraryBaselines: [UUID: LibraryBaseline]
    ) throws {
        persistTask?.cancel()
        var snapshot = AppStateSnapshot(
            libraries: libraries,
            selectedSidebar: selectedSidebar,
            currentDocument: currentDocument,
            pinnedInspector: pinnedInspector?.rawValue,
            appearance: appearance,
            libraryBaselines: libraryBaselines,
            welcomeCompleted: welcomeFlow.isComplete,
            lastSeenAppVersion: whatsNewUpgradeState.lastSeenAppVersion,
            pendingWhatsNewVersion: whatsNewUpgradeState.pendingWhatsNewVersion
        )
        if currentDocument == currentDocumentID {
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
            currentDocument: currentDocumentID,
            libraryBaselines: libraryBaselines
        )
    }

    public func saveImmediately() {
        noteDrafts.flush()
        passageSelection.flushReadingPosition()
        sourceEditor.readingPosition.flush()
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
            if !isRebuilding { self?.tagInventoryRevision &+= 1 }
        }
        searchSession.onSearchStateChange = { [weak self] state in
            self?.searchState = state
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
        searchSession.searchWorkspace(
            query: searchQuery,
            scope: searchScope,
            libraries: libraries,
            offlineLibraryIDs: offlineLibraryIDs,
            documentsByLibrary: documentsByLibrary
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
            let start = rendered.headings.first { $0.outline.slug == destination.matchedHeadingSlug }?.range.location ?? 0
            let text = rendered.attributedString.string as NSString
            guard let match = SearchPassage.match(destination, in: text, from: start) else { return }
            range = match
        }
        closeFind()
        findMatches = [range]
        currentFindMatchIndex = 0
        findRevision &+= 1
        isBacklinkHighlight = backlink != nil
        seedNavigationAnchor(at: range.location, in: rendered)
        pendingScrollTarget = .range(range)
        scrollRequestRevision &+= 1
    }

    /// A scroller can change the width before TextKit reports the first
    /// visible line. Seed that reflow once, then let scrolling replace it.
    private func seedNavigationAnchor(at offset: Int, in rendered: RenderedMarkdownDocument) {
        let fraction = Double(offset) / Double(max(1, rendered.attributedString.length))
        currentLiveAnchor = rendered.makeReadingAnchor(atCharacterOffset: offset, scrollFraction: fraction)
    }

    public func refreshBacklinksForCurrentDocument() {
        searchSession.refreshBacklinks(
            for: currentDocumentID,
            libraries: libraries,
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
        initialBaseline: Bool
    ) {
        // Never cancel prior per-library work or drop events during rebuild:
        // `SearchIndexCoordinator` merges dirty paths and drains catch-up work automatically.
        let libraryID = library.id
        lastSearchSyncTask = searchSession.indexSnapshot(
            for: library,
            snapshot: snapshot,
            reconciliation: reconciliation,
            initialBaseline: initialBaseline,
            pendingFullSync: &pendingFullSearchResyncLibraryIDs,
            isLibraryPresent: { [weak self] in
                self?.library(for: libraryID) != nil
            },
            onSynced: { [weak self] in
                guard let self else { return }
                self.tagInventoryRevision &+= 1
                if self.isSearchSelected && !self.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.executeSearchNow()
                }
                if self.currentDocumentID?.libraryID == libraryID {
                    self.refreshBacklinksForCurrentDocument()
                }
            }
        )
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
            onSettledRefresh: { [weak self] in
                guard let self else { return }
                if !self.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.executeSearchNow()
                }
                self.refreshBacklinksForCurrentDocument()
            }
        )
    }

    // MARK: - Recently Changed Queries & Selection

    public func selectRecentlyChanged(scope: FullTextSearchScope? = nil) {
        if let scope {
            recentlyChangedScope = scope
        }
        if middlePane == .recentlyChanged {
            ensureRecentlyChangedFreshIfNeeded()
        } else {
            middlePane = .recentlyChanged
        }
    }

    public func updateRecentlyChangedScope(_ newScope: FullTextSearchScope) {
        recentlyChangedScope = newScope
    }

    public func openRecentlyChangedItem(_ item: RecentlyChangedRowItem) {
        openDocument(
            item.documentID,
            recordHistory: true,
            keepMiddlePane: true
        )
    }

    public func rebuildRecentlyChangedItems() {
        invalidateRecentlyChangedItems(purgeStaleCache: true)
    }

    private var connectedRecentlyChangedDocumentCount: Int {
        var total = 0
        for library in libraries where !offlineLibraryIDs.contains(library.id) {
            total += documentsByLibrary[library.id]?.count ?? 0
        }
        return total
    }

    private func clearRecentlyChangedCache() {
        recentlyChangedSnapshot = .empty
        recentlyChangedItems = []
        visibleRecentlyChangedItems = []
        recentlyChangedDuplicateFileNames = []
    }

    private func cancelPendingRecentlyChangedRefresh() {
        recentlyChangedRefreshToken &+= 1
        recentlyChangedRefreshTask?.cancel()
        recentlyChangedRefreshTask = nil
        isLoadingRecentlyChanged = false
    }

    func invalidateRecentlyChangedItems(purgeStaleCache: Bool) {
        recentlyChangedDataVersion &+= 1
        recentlyChangedNeedsRebuild = true

        if purgeStaleCache {
            clearRecentlyChangedCache()
        }

        guard middlePane == .recentlyChanged else {
            cancelPendingRecentlyChangedRefresh()
            return
        }

        refreshRecentlyChangedItems(coalesceIfBusy: true)
    }

    private func ensureRecentlyChangedFreshIfNeeded() {
        guard middlePane == .recentlyChanged else { return }
        if recentlyChangedNeedsRebuild {
            refreshRecentlyChangedItems(coalesceIfBusy: false)
        } else {
            applyRecentlyChangedScopeFilter()
        }
    }

    private func refreshRecentlyChangedItems(coalesceIfBusy: Bool) {
        guard middlePane == .recentlyChanged else { return }

        let totalCount = connectedRecentlyChangedDocumentCount
        if totalCount == 0 || totalCount <= recentlyChangedSyncBuildThreshold {
            cancelPendingRecentlyChangedRefresh()
            let snapshot = RecentlyChangedPresentation.buildSnapshot(
                libraries: libraries,
                documentsByLibrary: documentsByLibrary,
                offlineLibraryIDs: offlineLibraryIDs
            )
            commitRecentlyChangedSnapshot(snapshot)
            return
        }

        let wasBusy = (recentlyChangedRefreshTask != nil)
        recentlyChangedRefreshToken &+= 1
        let token = recentlyChangedRefreshToken
        recentlyChangedRefreshTask?.cancel()
        isLoadingRecentlyChanged = true

        let coalesceDelay: Duration = (coalesceIfBusy && wasBusy) ? recentlyChangedBurstCoalesceDuration : .zero
        let customBuilder = recentlyChangedAsyncBuilder

        recentlyChangedRefreshTask = Task { [weak self] in
            if coalesceDelay > .zero {
                try? await Task.sleep(for: coalesceDelay)
            }
            guard !Task.isCancelled else { return }

            let prepared: (targetVersion: UInt64, inputs: [RecentlyChangedLibraryInput])? = {
                guard let self,
                      self.middlePane == .recentlyChanged,
                      self.recentlyChangedRefreshToken == token else {
                    return nil
                }
                let targetVersion = self.recentlyChangedDataVersion
                let inputs = RecentlyChangedPresentation.connectedLibraryInputs(
                    libraries: self.libraries,
                    documentsByLibrary: self.documentsByLibrary,
                    offlineLibraryIDs: self.offlineLibraryIDs
                )
                let currentTotal = inputs.reduce(0) { $0 + $1.items.count }
                if currentTotal == 0 || currentTotal <= self.recentlyChangedSyncBuildThreshold {
                    let snapshot = RecentlyChangedPresentation.buildSnapshot(from: inputs)
                    self.recentlyChangedRefreshTask = nil
                    self.isLoadingRecentlyChanged = false
                    self.commitRecentlyChangedSnapshot(snapshot)
                    return nil
                }
                return (targetVersion, inputs)
            }()

            guard let prepared else { return }
            let targetVersion = prepared.targetVersion
            let inputs = prepared.inputs

            let builtSnapshot: RecentlyChangedSnapshot?
            if let customBuilder {
                builtSnapshot = await customBuilder(inputs)
            } else {
                builtSnapshot = await Task.detached(priority: .userInitiated) {
                    guard !Task.isCancelled else { return nil }
                    let snapshot = RecentlyChangedPresentation.buildSnapshot(from: inputs)
                    guard !Task.isCancelled else { return nil }
                    return snapshot
                }.value
            }

            guard !Task.isCancelled,
                  let self,
                  self.middlePane == .recentlyChanged,
                  self.recentlyChangedRefreshToken == token,
                  self.recentlyChangedDataVersion == targetVersion else {
                return
            }

            self.recentlyChangedRefreshTask = nil
            self.isLoadingRecentlyChanged = false
            if let builtSnapshot {
                self.commitRecentlyChangedSnapshot(builtSnapshot)
            }
        }
    }

    private func commitRecentlyChangedSnapshot(_ snapshot: RecentlyChangedSnapshot) {
        recentlyChangedSnapshot = snapshot
        recentlyChangedItems = snapshot.allItems
        recentlyChangedNeedsRebuild = false
        recentlyChangedRebuildCount += 1
        applyRecentlyChangedScopeFilter()
    }

    private func applyRecentlyChangedScopeFilter() {
        let availableLibraries = searchLibraryOptions
        visibleRecentlyChangedItems = recentlyChangedSnapshot.items(
            for: recentlyChangedScope,
            availableLibraries: availableLibraries
        )
        recentlyChangedDuplicateFileNames = recentlyChangedSnapshot.duplicateFileNames(
            for: recentlyChangedScope,
            availableLibraries: availableLibraries
        )
    }

    // MARK: - Review Inbox Queries & Explicit Actions

    public func selectReviewInbox() {
        middlePane = .reviewInbox
        Task { [weak self] in
            await self?.refreshReviewInboxFromStore()
        }
    }

    public func refreshReviewInbox() {
        refreshReviewInboxTask?.cancel()
        let generation = monitoringGeneration
        isRefreshingReviewInbox = true
        let monitoringReady = ensureMonitoringEventLoopStarted()
        let libraryIDs = libraries.map(\.id)
        refreshReviewInboxTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.monitoringGeneration == generation {
                    self.isRefreshingReviewInbox = false
                }
            }
            await monitoringReady.value
            guard !Task.isCancelled, self.monitoringGeneration == generation else { return }

            for libID in libraryIDs {
                guard !Task.isCancelled, self.monitoringGeneration == generation else { return }
                guard self.library(for: libID) != nil,
                      self.blockedMismatchedRootByLibrary[libID] == nil else {
                    continue
                }
                let isMonitored = await self.changeMonitor.isMonitoring(libraryID: libID)
                guard !Task.isCancelled, self.monitoringGeneration == generation else { return }
                guard let currentLib = self.library(for: libID),
                      self.blockedMismatchedRootByLibrary[libID] == nil else {
                    continue
                }
                if isMonitored {
                    _ = await self.changeMonitor.rescan(libraryID: currentLib.id, forceFullHash: true)
                } else {
                    _ = await self.changeMonitor.startMonitoring(currentLib, baseline: self.libraryBaselines[currentLib.id])
                }
                if Task.isCancelled || self.monitoringGeneration != generation {
                    await self.changeMonitor.stopMonitoring(libraryID: libID)
                    return
                }
                if self.library(for: libID) == nil {
                    await self.changeMonitor.stopMonitoring(libraryID: libID)
                }
            }
            guard !Task.isCancelled, self.monitoringGeneration == generation else { return }
            _ = await self.consumePendingMCPReviewRequests(forLibraryID: nil)
            guard !Task.isCancelled, self.monitoringGeneration == generation else { return }
            await self.refreshReviewInboxFromStore()
        }
    }

    public func refreshReviewInboxFromStore() async {
        reviewInboxRefreshToken &+= 1
        let refreshToken = reviewInboxRefreshToken

        guard let reviewInboxStore else {
            reviewInboxEntries = []
            changedSinceReading = []
            reviewBaselineEstablished = false
            return
        }

        let presentDocs = await reviewInboxStore.inboxCandidates()
        let states = libraries.isEmpty ? [] : await reviewInboxStore.allLibraryStates()
        guard reviewInboxRefreshToken == refreshToken else { return }

        let connectedIDs = Set(libraries.map(\.id)).subtracting(offlineLibraryIDs)
        let connectedDocs = presentDocs.filter { connectedIDs.contains($0.id.libraryID) }
        changedSinceReading = Set(connectedDocs.lazy.filter(\.hasChangesSinceLastRead).map(\.id))
        let libraryNamesByID = Dictionary(uniqueKeysWithValues: libraries.map { ($0.id, $0.displayName) })
        reviewInboxEntries = ReviewInboxPresentationAdapter.makeRowItems(
            from: connectedDocs,
            libraryNamesByID: libraryNamesByID
        )

        if let receipt = reviewedReceipt, !reviewInboxEntries.contains(where: { $0.id == receipt.id && $0.isReviewed }) {
            reviewedReceipt = nil
        }
        if connectedIDs.isEmpty {
            reviewBaselineEstablished = false
        } else {
            let baselinedIDs = Set(states.filter(\.isBaselined).map(\.libraryID))
            reviewBaselineEstablished = connectedIDs.contains { baselinedIDs.contains($0) }
        }

        if let currentDocumentID {
            await refreshCurrentDocumentReviewState(for: currentDocumentID)
        }
    }

    private func refreshCurrentDocumentReviewState(for documentID: DocumentID) async {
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

    func recordInboxDecision(_ result: ReviewActionResult) {
        guard case .applied(let state) = result else { return }
        inboxAnnouncementTask?.cancel()
        guard let entry = reviewInboxEntries.first(where: {
            $0.documentID == state.id && $0.revisionState.currentRevisionID == state.currentRevision
        }) else { return }
        if state.status == .reviewed, entry.isReviewed {
            reviewedReceipt = entry
            if isReviewInboxSelected && !isDistractionFree {
                inboxCursor.update(visibleInbox, sameIdentity: { $0.documentID == $1.documentID })
            }
        } else {
            guard state.isPendingInInbox, entry.needsReview else { return }
            if reviewedReceipt?.documentID == state.id { reviewedReceipt = nil }
        }

        // Let VoiceOver finish processing the list's change of focus before speaking
        // the result. Recheck the revision and Return target after that transition.
        inboxAnnouncementTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let message = self?.inboxDecisionAnnouncement(for: entry),
                  let app = NSApp, app.isActive else { return }
            NSAccessibility.post(element: app, notification: .announcementRequested, userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue
            ])
        }
    }

    func inboxDecisionAnnouncement(for entry: ReviewInboxRowItem) -> String? {
        guard reviewInboxEntries.contains(where: { $0.id == entry.id && $0.isReviewed == entry.isReviewed }) else { return nil }
        if !entry.isReviewed { return "\(entry.fileName) returned to Needs Review." }
        var message = "\(entry.fileName) reviewed in Inbox."
        if readerReviewReceipt?.id == entry.id || inboxReviewReceipt?.id == entry.id {
            message += " Undo is available."
        }
        if isReviewInboxSelected && !isDistractionFree, let next = nextInboxTarget {
            message += " Return opens \(next.title)."
        }
        return message
    }

    var nextInboxTarget: ReviewInboxRowItem? {
        inboxCursor.nextInboxTarget(in: visibleInbox, excluding: currentDocumentID)
    }

    public func markInboxEntryReviewed(_ entry: ReviewInboxRowItem) {
        guard let reviewInboxStore else { return }
        let expectedRevision = entry.revisionState.currentRevisionID
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await reviewInboxStore.markReviewed(
                    documentID: entry.documentID,
                    expectedRevision: expectedRevision
                )
                await self.handleReviewActionResult(result, actionVerb: "marked reviewed", documentTitle: entry.title)
                self.recordInboxDecision(result)
            } catch {
                self.showBanner("Could not mark “\(entry.title)” reviewed: \(error.localizedDescription)", kind: .warning)
            }
        }
    }

    public func reopenInboxEntryReview(_ entry: ReviewInboxRowItem) {
        guard let reviewInboxStore else { return }
        let expectedRevision = entry.revisionState.currentRevisionID
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await reviewInboxStore.markUnreviewed(
                    documentID: entry.documentID,
                    expectedRevision: expectedRevision
                )
                await self.handleReviewActionResult(result, actionVerb: "returned to Needs Review", documentTitle: entry.title)
                self.recordInboxDecision(result)
            } catch {
                self.showBanner("Could not reopen review for “\(entry.title)”: \(error.localizedDescription)", kind: .warning)
            }
        }
    }

    public func markInboxEntriesReviewed(_ entries: [ReviewInboxRowItem]) {
        guard let reviewInboxStore, !entries.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            let (appliedCount, staleCount) = await reviewInboxStore.reviewPending(entries)
            await self.refreshReviewInboxFromStore()
            if staleCount > 0 {
                self.showBanner(
                    "Marked \(appliedCount) reviewed. \(staleCount) changed on disk and stayed in Needs Review.",
                    kind: .info
                )
            }
        }
    }

    public func markCurrentDocumentRead() {
        guard let docID = currentDocumentID,
              let loaded = loadedDocument,
              let revision = currentDocumentRevision,
              let reviewInboxStore else { return }

        let token = activeLoadToken
        let sourceText: String? = loaded.isTruncatedExcerpt ? nil : loaded.sourceText

        markReadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await reviewInboxStore.markRead(
                    documentID: docID,
                    expectedRevision: revision,
                    sourceText: sourceText
                )
                switch result {
                case .applied:
                    await self.refreshReviewInboxFromStore()
                case .rejected(let rejection):
                    guard token == self.activeLoadToken,
                          self.currentDocumentID == docID,
                          self.currentDocumentRevision == revision else {
                        return
                    }
                    let rejectedStoreRevision: String?
                    switch rejection {
                    case .staleRevision(_, _, let currentRevision):
                        rejectedStoreRevision = currentRevision
                    case .unknownDocument, .documentUnavailable:
                        rejectedStoreRevision = nil
                    }
                    self.deferredReadReceipt = DeferredReadReceipt(
                        token: token,
                        documentID: docID,
                        revision: revision,
                        sourceText: sourceText,
                        rejectedStoreRevision: rejectedStoreRevision
                    )
                    if self.library(for: docID.libraryID) != nil && !self.scanningLibraryIDs.contains(docID.libraryID) {
                        _ = await self.changeMonitor.rescan(libraryID: docID.libraryID, forceFullHash: false)
                    }
                    await self.refreshReviewInboxFromStore()
                }
            } catch {
                self.showBanner("Could not mark “\(docID.fileName)” read: \(error.localizedDescription)", kind: .warning)
            }
        }
    }

    public func markCurrentDocumentReviewed() {
        guard let docID = currentDocumentID,
              let revision = currentDocumentRevision,
              let reviewInboxStore else { return }

        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await reviewInboxStore.markReviewed(
                    documentID: docID,
                    expectedRevision: revision
                )
                await self.handleReviewActionResult(result, actionVerb: "marked reviewed", documentTitle: docID.fileName)
                self.recordInboxDecision(result)
            } catch {
                self.showBanner("Could not mark “\(docID.fileName)” reviewed: \(error.localizedDescription)", kind: .warning)
            }
        }
    }

    private func handleReviewActionResult(
        _ result: ReviewActionResult,
        actionVerb: String,
        documentTitle: String
    ) async {
        await refreshReviewInboxFromStore()
        switch result {
        case .applied:
            break
        case .rejected(.staleRevision(let docID, _, _)):
            showBanner("“\(documentTitle)” changed on disk before it could be \(actionVerb).", kind: .warning)
            if library(for: docID.libraryID) != nil {
                _ = await changeMonitor.rescan(libraryID: docID.libraryID, forceFullHash: false)
            }
        case .rejected(.documentUnavailable):
            showBanner("“\(documentTitle)” is currently unavailable.", kind: .warning)
        case .rejected(.unknownDocument):
            break
        }
    }

    // MARK: - Status Banner

    public func showBanner(_ message: String, detail: String? = nil, kind: StatusBanner.Kind = .info) {
        let banner = StatusBanner(kind: kind, message: message, detail: detail)
        statusBanner = banner
        setDetailsVisible(false, forBanner: banner.id)
    }

    func setDetailsVisible(_ visible: Bool, forBanner id: UUID) {
        guard statusBanner?.id == id else { return }
        bannerDismissTask?.cancel()
        if visible {
            bannerDismissTask = nil
            return
        }
        bannerDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.statusBanner = nil
        }
    }

    public func dismissBanner() {
        bannerDismissTask?.cancel()
        statusBanner = nil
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
                    libraries: $0, selectedSidebar: selectedSidebar, currentDocument: currentDocumentID,
                    libraryBaselines: libraryBaselines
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
        let panel = NSOpenPanel()
        panel.title = "Add Library Folder"
        panel.prompt = "Add Library"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        if panel.runModal() == .OK {
            addLibraries(urls: panel.urls)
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
        guard library(for: libraryID) != nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Reconnect “\(libraryLabel(for: libraryID))”"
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
        let canonical: URL
        switch WorkspaceLibraries.validate(url, among: libraries) {
        case .available(let root):
            canonical = root
        case .unavailable:
            let name = url.lastPathComponent
            let folder = name.isEmpty || name == "/" ? "that folder" : "“\(name)”"
            showBanner("We couldn’t open \(folder). Check that you can open it in Finder, then try again.", kind: .warning)
            return nil
        case .overlap(let overlap):
            let existing = overlap.existingLibrary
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
        let record = LibraryRecord(
            displayName: displayName,
            rootPath: canonical.path,
            bookmarkData: bookmark,
            rootIdentity: LibraryRootIdentity.capture(at: canonical)
        )
        noteDrafts.park()
        if libraries.isEmpty { focusFirstResultIn = record.id }
        libraries.append(record)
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
            change, libraryID: id, using: changeMonitor, after: monitoringReady
        ) { [weak self] in
            guard let self, self.monitoringGeneration == generation else { return nil }
            return self.library(for: id)
        }
    }

    public func reconnectLibrary(id: UUID, to newURL: URL) {
        guard let index = libraries.firstIndex(where: { $0.id == id }) else { return }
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

        let bookmark = try? canonical.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let previousRootPath = libraries[index].rootPath
        let previousBookmark = libraries[index].bookmarkData
        let previousReset = libraries[index].pendingReviewReset
        let previousRootIdentity = libraries[index].rootIdentity
        let previousLastDocumentPath = libraries[index].lastDocumentPath
        let previousReadingPositions = libraries[index].readingPositions
        let previousBaseline = libraryBaselines[id]
        libraries[index].rootPath = canonical.path
        libraries[index].bookmarkData = bookmark
        libraries[index].rootIdentity = candidateIdentity
        if didReplaceRoot {
            libraries[index].pendingReviewReset = .queueAndInbox
            libraries[index].lastDocumentPath = nil
            libraries[index].readingPositions = [:]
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
            libraries[index].readingPositions = previousReadingPositions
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

        if didReplaceRoot || cleanReplacementResetState[id] == .needsReviewResetAndBaseline {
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
        lastMonitoringTask = Task { [weak self] in
            guard let self else { return }
            await monitoringReady.value
            guard !Task.isCancelled, self.monitoringGeneration == generation else { return }
            await self.cleanReplacementResetTasks[id]?.value
            guard !Task.isCancelled, self.monitoringGeneration == generation,
                  self.cleanReplacementResetState[id] != .needsReviewResetAndBaseline,
                  let currentLib = self.library(for: id),
                  currentLib.rootPath == updatedLibrary.rootPath,
                  currentLib.rootIdentity == updatedLibrary.rootIdentity else { return }
            let result: Result<LibraryScanOutcome, LibraryScanError>
            if didReplaceRoot {
                result = await self.changeMonitor.startMonitoring(currentLib, baseline: nil)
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
            if case .success(let outcome) = result {
                self.scanningLibraryIDs.remove(id)
                let didMutate = await self.consumePendingMCPReviewRequests(forLibraryID: id)
                if didMutate, !Task.isCancelled, self.monitoringGeneration == generation {
                    await self.refreshReviewInboxFromStore()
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
                        self.openDocument(current, recordHistory: false, userInitiated: false)
                    } else if let renamedTarget = outcome.reconciliation?.renamed[current],
                              outcome.snapshot.documents[renamedTarget] != nil {
                        self.openDocument(renamedTarget, recordHistory: false, userInitiated: false)
                    } else {
                        self.clearActiveDocument()
                    }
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

    public func moveLibraries(fromOffsets source: IndexSet, toOffset destination: Int) {
        libraries.move(fromOffsets: source, toOffset: destination)
        saveImmediately()
    }

    public func moveLibrary(id: UUID, offset: Int) {
        guard let currentIndex = libraries.firstIndex(where: { $0.id == id }) else { return }
        let targetIndex = currentIndex + offset
        guard libraries.indices.contains(targetIndex) else { return }
        let item = libraries.remove(at: currentIndex)
        libraries.insert(item, at: targetIndex)
        saveImmediately()
    }

    public func libraryRemovalBlocker(for id: UUID) -> AppEditorController.LibraryRemovalBlocker? {
        sourceEditor.libraryRemovalBlocker(for: id)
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
        var candidateBaselines = libraryBaselines
        candidateBaselines[id] = nil
        let candidateSidebar: SidebarSelection = (selectedSidebar.libraryID == id) ? .allLibraries : selectedSidebar
        let candidateDocument: DocumentID? = (currentDocumentID?.libraryID == id) ? nil : currentDocumentID

        do {
            try persistStateSnapshot(
                libraries: candidateLibraries,
                selectedSidebar: candidateSidebar,
                currentDocument: candidateDocument,
                libraryBaselines: candidateBaselines
            )
        } catch {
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
        try? researchService.revokeFolderGrant(for: id)
        libraries = candidateLibraries
        documentsByLibrary[id] = nil
        folderTreesByLibrary[id] = nil
        latestSnapshotsByLibrary[id] = nil
        pendingItemScans[id] = nil
        if lastTrashedItem?.libraryID == id { lastTrashedItem = nil; itemFeedback.recovery = nil }
        if itemFeedback.receipt?.target.id.libraryID == id { itemFeedback.receipt = nil }
        libraryBaselines = candidateBaselines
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
        backHistory.removeAll { $0.documentID.libraryID == id }
        forwardHistory.removeAll { $0.documentID.libraryID == id }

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
        clearRecentlyChangedCache()
        if recentlyChangedScope == .library(id) {
            recentlyChangedScope = .allLibraries
        }
        invalidateRecentlyChangedItems(purgeStaleCache: true)
        reviewInboxRefreshToken &+= 1
        reviewInboxEntries.removeAll { $0.documentID.libraryID == id }
        if libraries.isEmpty {
            reviewBaselineEstablished = false
        }
        libraryStateDidChange(id)
        if currentDocumentID?.libraryID == id {
            clearActiveDocument()
            persistTask?.cancel()
        }
        refreshMCPAccessState()

        let cleanupTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.activeRemoveLibraryTasks.removeValue(forKey: id)
            }
            await self.sourceEditor.settlePendingWork(forLibraryID: id)
            await self.persistence.removeBearRecord(libraryID: id)
            await self.changeMonitor.stopMonitoring(libraryID: id)
            await self.purgeMCPReviewRequests(forLibraryID: id)
            try? await self.searchCoordinator.removeLibrary(id)
            if let reviewInboxStore = self.reviewInboxStore {
                do {
                    try await reviewInboxStore.removeLibrary(id)
                } catch {
                    CrashReporting.record(error, operation: "review_store.remove_library")
                    self.reviewStoreErrorMessage = "Could not clear review state for removed library: \(error.localizedDescription)"
                    self.showBanner(self.reviewStoreErrorMessage!, kind: .warning)
                }
            }
            await self.revisionOpenTask?.value
            await self.purgeM4Stores(forLibraryID: id)
            await self.refreshReviewInboxFromStore()
            if self.isSearchSelected && !self.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.executeSearchNow()
            }
            self.refreshBacklinksForCurrentDocument()
        }
        activeRemoveLibraryTasks[id] = cleanupTask
        lastRemoveLibraryTask = cleanupTask

        if case .grantStoreInvalidFailClosed = revocationOutcome {
            showBanner(
                "Removed “\(lib.displayName)” from Neon Ink and cleared its local drafts, notes, comments, and approvals. Folder on disk was left untouched. Agent sharing settings still need reset.",
                kind: .warning
            )
        } else {
            showBanner(
                "Removed “\(lib.displayName)” from Neon Ink and cleared its local drafts, notes, comments, and approvals. Folder on disk was left untouched.",
                kind: .info
            )
        }
    }

    public func refreshAllLibraries() {
        for lib in libraries {
            scanLibrary(id: lib.id, openRestoredDocumentIfCurrent: false)
        }
    }

    public func scanLibrary(id: UUID, openRestoredDocumentIfCurrent: Bool = false, forceFullHash: Bool = true) {
        guard library(for: id) != nil else { return }
        let generation = monitoringGeneration
        let monitoringReady = ensureMonitoringEventLoopStarted()
        scanningLibraryIDs.insert(id)
        let savedBaseline = libraryBaselines[id]
        lastMonitoringTask = Task { [weak self] in
            guard let self else { return }
            await monitoringReady.value
            guard !Task.isCancelled, self.monitoringGeneration == generation else { return }
            guard self.library(for: id) != nil else { return }
            let isMonitored = await self.changeMonitor.isMonitoring(libraryID: id)
            guard !Task.isCancelled, self.monitoringGeneration == generation else { return }
            guard let currentLib = self.library(for: id) else { return }
            let requested = self.pendingEditorSaves.filter { $0.key.libraryID == id }
            let result: Result<LibraryScanOutcome, LibraryScanError>
            if isMonitored {
                result = await self.changeMonitor.rescan(libraryID: currentLib.id, forceFullHash: forceFullHash)
            } else {
                result = await self.changeMonitor.startMonitoring(
                    currentLib,
                    baseline: self.libraryBaselines[currentLib.id] ?? savedBaseline
                )
            }
            guard !Task.isCancelled, self.monitoringGeneration == generation, self.library(for: id) != nil else {
                await self.changeMonitor.stopMonitoring(libraryID: id)
                return
            }
            self.trackNewNoteScan(result)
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
                guard !Task.isCancelled, self.monitoringGeneration == generation, self.library(for: id) != nil else { return }
            }
            if case .success = result,
               openRestoredDocumentIfCurrent,
               let current = self.currentDocumentID,
               current.libraryID == id {
                self.openDocument(current, recordHistory: false, userInitiated: false)
            }
        }
    }

    // MARK: - Document Listing & Selection

    public var visibleDocuments: [DocumentItem] {
        WorkspaceDocumentList.documents(
            in: documentScope, filter: listFilterQuery, libraries: libraries, documentsByLibrary: documentsByLibrary,
            favorites: documentScope == .favorites ? Set(favorites.keys.filter(isFavorite)) : [],
            libraryLabels: documentScope == .favorites && !listFilterQuery.isEmpty
                ? Dictionary(uniqueKeysWithValues: libraries.map { ($0.id, libraryLabel(for: $0.id)) }) : [:]
        )
    }

    public var duplicateFileNamesInVisibleList: Set<String> {
        WorkspaceDocumentList.duplicateFileNames(in: visibleDocuments)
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

    func cancelPendingOpen() {
        newNotePermit?.revoke()
        if pendingLinkChoice?.inlineImageDownload != nil { pendingLinkChoice = nil }
        documentDownload = nil
        openPreflightTask?.cancel()
        openPreflightTask = nil
        pendingOpen = nil
    }

    public func clearActiveDocument() {
        cancelPendingOpen()
        resumeDestination = nil
        sourceEditor.documentWillChange()
        documentReview.reset()
        activeLoadToken &+= 1
        activeRenderToken &+= 1
        pendingViewReceipt = nil
        deferredReadReceipt = nil
        documentLoadTask?.cancel()
        renderTask?.cancel()
        isLoadingDocument = false
        isRenderingDocument = false
        currentDocumentID = nil
        currentDocumentRevision = nil
        currentDocumentReviewState = nil
        currentDocumentComparison = nil
        isDocumentChangesPresented = false
        loadedDocument = nil
        clearRenderedDocument()
        activeHeadingID = nil
        backlinksState = .noDocumentSelected
        presentationState.reset()
        clearFindMatches()
        scheduleSave()
    }

    private func canLoadAfterRootReset(_ id: DocumentID, token: UInt64) async -> Bool {
        if cleanReplacementResetState[id.libraryID] == .needsReviewResetAndBaseline {
            await cleanReplacementResetTasks[id.libraryID]?.value
        }
        guard !Task.isCancelled, activeLoadToken == token, currentDocumentID == id else { return false }
        guard cleanReplacementResetState[id.libraryID] != .needsReviewResetAndBaseline else {
            isLoadingDocument = false
            return false
        }
        return true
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
              !isFindPresented, !isDocumentChangesPresented else {
            navigationDestination = nil
            return
        }
        sourceEditor.selectMode(navigationDestination?.mode ?? .live)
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
        let remapped = ReadingAnchorRemapper.remap(anchor: anchor, to: snapshot)
        return EditorSelection(location: remapped.utf16Offset)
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

    func startDocumentOpen(_ request: DocumentOpenRequest) {
        let docID = request.id
        if request.userInitiated {
            leaveItemContext()
        } else if hasPendingReaderOpen {
            return
        }
        guard let target = library(for: docID.libraryID) else { return }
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
            self.beginDocumentLoad(
                docID,
                recordHistory: request.recordHistory,
                targetAnchor: request.targetAnchor,
                targetSlug: request.targetSlug,
                keepMiddlePane: request.keepMiddlePane,
                userInitiated: request.userInitiated
            )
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

    private func beginDocumentLoad(
        _ docID: DocumentID,
        recordHistory: Bool,
        targetAnchor: ReadingAnchor?,
        targetSlug: String?,
        keepMiddlePane: Bool,
        userInitiated: Bool
    ) {
        guard let libIndex = libraries.firstIndex(where: { $0.id == docID.libraryID }) else { return }
        // Save current anchor before switching away (only when that document is actually loaded,
        // so launch restore or failed loads never overwrite a persisted anchor with an empty default).
        if let existing = currentDocumentID, loadedDocument?.id == existing {
            persistCurrentAnchor(for: existing)
        }

        let isSwitchingDocument = (currentDocumentID != docID)
        if recordHistory, let old = currentDocumentID, old != docID {
            backHistory.append(navigationEntry(old))
            forwardHistory.removeAll()
        }
        // Search passages, links to a specific heading and Inbox reviews target
        // the full reader. Launch may supply a saved mode. Ordinary opens start in Live.
        let targetsReader = navigationDestination?.mode == .read || searchDestination != nil || targetSlug?.isEmpty == false
            || (keepMiddlePane && isReviewInboxSelected)
        pendingLivePreviewID = !targetsReader && (isSwitchingDocument || loadedDocument == nil || navigationDestination?.mode != nil) ? docID : nil
        // A search result can target the note already open in Live. Close it
        // through the usual draft-preserving path so the match is visible.
        // On ordinary opens, preflight may have already recovered the target.
        let restoredTarget = sourceEditor.isEditing && sourceEditor.session.documentID == docID
        if targetsReader || (isSwitchingDocument && !restoredTarget) {
            sourceEditor.documentWillChange()
        }
        documentReview.reset()

        activeLoadToken &+= 1
        activeRenderToken &+= 1
        let loadToken = activeLoadToken
        pendingViewReceipt = nil
        deferredReadReceipt = nil
        documentLoadTask?.cancel()
        renderTask?.cancel()
        isRenderingDocument = false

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
        clearFindMatches()

        // Ensure sidebar scope doesn't hide the opened document when browsing libraries
        if !keepMiddlePane {
            if case .library(let scopedID) = selectedSidebar, scopedID != docID.libraryID {
                reconcileSidebar(.library(docID.libraryID))
            } else if case .folder(let scopedID, let folderPath) = selectedSidebar {
                if scopedID != docID.libraryID || !WorkspaceDocumentList.matchesFolderPrefix(folderPath + "/", path: docID.relativePath) {
                    reconcileSidebar(.library(docID.libraryID))
                }
            }
        }

        refreshBacklinksForCurrentDocument()

        let library = libraries[libIndex]
        let savedAnchor = targetAnchor ?? library.readingPositions[docID.relativePath]
        pendingLinkHeading = navigationDestination?.linkHeading.map { (loadToken, $0) }
        pendingHeadingCheck = nil
        if let targetSlug, !targetSlug.isEmpty {
            pendingHeadingCheck = (loadToken, targetSlug)
            pendingScrollTarget = .headingSlug(targetSlug)
        } else if let savedAnchor {
            pendingScrollTarget = .anchor(savedAnchor)
        } else {
            pendingScrollTarget = .characterOffset(0)
        }
        currentLiveAnchor = savedAnchor ?? ReadingAnchor()

        isLoadingDocument = true
        loadedDocument = nil
        clearRenderedDocument()
        activeHeadingID = nil
        saveImmediately()

        let reviewStore = reviewInboxStore

        documentLoadTask = Task { [weak self] in
            guard await self?.canLoadAfterRootReset(docID, token: loadToken) == true else { return }
            let loadOutcome: Result<WorkspaceDocument, Error>
            do {
                loadOutcome = await .success(try WorkspaceDocument.read(
                    docID, in: library, reviewStore: reviewStore
                ))
            } catch {
                loadOutcome = .failure(error)
            }

            guard !Task.isCancelled, let self, self.activeLoadToken == loadToken, self.currentDocumentID == docID else {
                return
            }
            // Review and root checks below can suspend. Keep the pending surface
            // until the document or its error is ready, even on an early return.
            defer {
                if self.activeLoadToken == loadToken { self.isLoadingDocument = false }
            }

            switch loadOutcome {
            case .failure(let error):
                self.showBanner("Could not open \(docID.fileName): \(error.localizedDescription)", kind: .warning)
                self.loadedDocument = nil
                self.clearRenderedDocument()
                self.currentDocumentRevision = nil
            case .success(let result):
                let loaded = result.document
                let loadedRevision = loaded.contentRevision
                guard self.library(for: docID.libraryID) != nil else {
                    return
                }
                let postLoadGuardOutcome = await self.applyRootGuardAsync(
                    for: docID.libraryID,
                    context: .documentLoad,
                    showMissingBanner: userInitiated
                )
                guard !Task.isCancelled, self.activeLoadToken == loadToken, self.currentDocumentID == docID else {
                    return
                }
                guard case .allowed(let didReplaceRoot) = postLoadGuardOutcome, !didReplaceRoot else {
                    return
                }

                self.isLoadingDocument = false
                self.loadedDocument = loaded
                self.currentDocumentRevision = loadedRevision
                self.currentDocumentReviewState = result.reviewState
                self.currentDocumentComparison = result.comparison
                self.presentationState.applyLoadedDocument(loaded)
                self.sourceEditor.documentDidLoad()

                self.pendingViewReceipt = PendingViewReceipt(
                    token: loadToken,
                    documentID: docID,
                    revision: loadedRevision,
                    sourceText: loaded.isTruncatedExcerpt ? nil : loaded.sourceText,
                    shouldMarkReadOnSuccess: userInitiated
                )

                if loaded.canRenderRichMarkdown, let ast = loaded.parsedDocument {
                    if self.showSourceView, self.isFindPresented {
                        self.recomputeFindMatches()
                    }
                    self.startRender(
                        document: ast,
                        outline: loaded.outline,
                        snapshot: self.activeThemeSnapshot,
                        width: self.effectiveRenderWidth,
                        loadToken: loadToken,
                        pendingRemap: nil
                    )
                } else {
                    if self.pendingLinkHeading?.token == loadToken {
                        self.showBanner("Heading navigation requires a formatted note.", kind: .warning)
                        self.pendingLinkHeading = nil
                    }
                    self.clearRenderedDocument()
                    self.scrollRequestRevision += 1
                    if self.isFindPresented && !self.findQuery.isEmpty {
                        self.recomputeFindMatches()
                    }
                    // For source mode (forced fallback or non-HTML), viewing succeeded immediately.
                    // For isolated HTML preview, defer marking read until the matching navigation finishes.
                    if !self.presentationMode.isIsolatedHTML {
                        self.completeSuccessfulUserViewIfPending(for: docID, token: loadToken)
                    }
                }

                await self.documentReview.refresh()
            }
        }
    }

    /// Reloads the currently open document after an external disk edit or rename without marking
    /// the revision read, while preserving reading anchor via `ReadingAnchorRemapper` and keeping
    /// prior last-read diff available.
    func reloadCurrentDocumentPreservingAnchor(
        for docID: DocumentID,
        expectedRevision: String?,
        skipEntryRootGuard: Bool = false
    ) {
        guard currentDocumentID == docID, let library = library(for: docID.libraryID) else { return }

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
            let savedAnchor = library.readingPositions[docID.relativePath]
            if let savedAnchor {
                pendingScrollTarget = .anchor(savedAnchor)
                currentLiveAnchor = savedAnchor
            } else {
                pendingScrollTarget = .characterOffset(0)
                currentLiveAnchor = ReadingAnchor()
            }
            isLoadingDocument = true
        }

        // Reconciliation can acknowledge a save while this load is still in flight.
        let editorSave = pendingEditorSaves[docID]
        let previous = loadedDocument.flatMap { document in
            currentDocumentRevision.map { (revision: $0, text: document.sourceText) }
        }
        let existingComparison = loadedDocumentComparison

        activeLoadToken &+= 1
        pendingLinkHeading = linkedHeading.map { (activeLoadToken, $0) }
        activeRenderToken &+= 1
        let loadToken = activeLoadToken
        pendingViewReceipt = nil
        deferredReadReceipt = nil
        documentLoadTask?.cancel()
        renderTask?.cancel()
        isRenderingDocument = false

        let reviewStore = reviewInboxStore

        documentLoadTask = Task { [weak self, revisionOpenTask, generation = monitoringGeneration] in
            if !skipEntryRootGuard {
                await revisionOpenTask?.value
                guard let self, !Task.isCancelled, self.monitoringGeneration == generation,
                      self.activeLoadToken == loadToken, self.currentDocumentID == docID else { return }
                guard await self.authorizeDocumentLoad(library, generation: generation, showMissingBanner: false) else {
                    if self.activeLoadToken == loadToken { self.isLoadingDocument = false }
                    return
                }
            }
            guard await self?.canLoadAfterRootReset(docID, token: loadToken) == true else { return }
            // A refresh is passive, even when Finder evicted the visible file
            // between the monitor event and this read. Keep the last good view.
            let drive = ICloudDrive.current
            let local = await Task.detached(priority: .userInitiated) {
                drive.metadata(in: library, relativePath: docID.relativePath).isLocal
            }.value
            guard !Task.isCancelled, self?.activeLoadToken == loadToken, self?.currentDocumentID == docID else { return }
            guard local else {
                self?.isLoadingDocument = false
                return
            }
            let loadOutcome: Result<WorkspaceDocument, Error>
            do {
                loadOutcome = await .success(try WorkspaceDocument.read(
                    docID, in: library, reviewStore: reviewStore, previous: previous, comparison: existingComparison
                ))
            } catch {
                loadOutcome = .failure(error)
            }

            guard !Task.isCancelled, let self, self.activeLoadToken == loadToken, self.currentDocumentID == docID else {
                return
            }
            // Review and root checks below can suspend. Keep the pending surface
            // until the document or its error is ready, even on an early return.
            defer {
                if self.activeLoadToken == loadToken { self.isLoadingDocument = false }
            }

            switch loadOutcome {
            case .failure:
                // File may be mid-write or vanished; keep existing rendered view intact.
                return
            case .success(let result):
                let loaded = result.document
                let loadedRevision = loaded.contentRevision
                guard self.library(for: docID.libraryID) != nil else {
                    return
                }
                let postReloadGuardOutcome = await self.applyRootGuardAsync(
                    for: docID.libraryID,
                    context: .documentLoad,
                    showMissingBanner: false
                )
                guard !Task.isCancelled, self.activeLoadToken == loadToken, self.currentDocumentID == docID else {
                    return
                }
                guard case .allowed(let didReplaceRoot) = postReloadGuardOutcome, !didReplaceRoot else {
                    return
                }

                // Only discard the comparison once the scan confirms both
                // identity and bytes, even if the reload finishes first.
                let savedState = editorSave?.revision == loadedRevision ? editorSave?.acknowledgedState : nil
                if result.changedWhileOpen { self.dismissedChangeRevision = nil }
                self.isLoadingDocument = false
                self.loadedDocument = loaded
                self.currentDocumentRevision = loadedRevision
                self.currentDocumentReviewState = savedState ?? result.reviewState
                self.currentDocumentComparison = savedState == nil ? result.comparison : nil
                if !hadLoadedDocument {
                    self.presentationState.reset()
                }
                self.presentationState.applyLoadedDocument(loaded)
                self.sourceEditor.documentDidLoad()

                // Only a matching editor receipt can advance read state on a passive reload.
                self.pendingViewReceipt = PendingViewReceipt(
                    token: loadToken,
                    documentID: docID,
                    revision: loadedRevision,
                    sourceText: loaded.isTruncatedExcerpt ? nil : loaded.sourceText,
                    shouldMarkReadOnSuccess: false
                )

                if self.presentationMode == .richMarkdown,
                   loaded.canRenderRichMarkdown,
                   let ast = loaded.parsedDocument {
                    self.startRender(
                        document: ast,
                        outline: loaded.outline,
                        snapshot: self.activeThemeSnapshot,
                        width: self.effectiveRenderWidth,
                        loadToken: loadToken,
                        pendingRemap: priorRemap
                    )
                } else {
                    if self.presentationMode.isSourceMode, let priorRemap {
                        let newSourceSnapshot = AnchorDocumentSnapshot.source(text: loaded.sourceText, format: loaded.format)
                        let remapped = ReadingAnchorRemapper.remap(
                            context: priorRemap.priorContext,
                            from: priorRemap.priorSnapshot,
                            to: newSourceSnapshot
                        )
                        self.currentLiveAnchor = remapped.anchor
                        self.persistCurrentAnchor(for: docID)
                        self.pendingScrollTarget = .characterOffset(remapped.utf16Offset)
                    }

                    if loaded.canRenderRichMarkdown, let ast = loaded.parsedDocument {
                        self.startRender(
                            document: ast,
                            outline: loaded.outline,
                            snapshot: self.activeThemeSnapshot,
                            width: self.effectiveRenderWidth,
                            loadToken: loadToken,
                            pendingRemap: nil
                        )
                    } else {
                        if linkedHeading != nil {
                            self.pendingLinkHeading = nil
                            self.showBanner("Heading navigation requires a formatted note.", kind: .warning)
                        }
                        self.clearRenderedDocument()
                    }

                    self.scrollRequestRevision += 1
                    if self.isFindPresented && !self.findQuery.isEmpty {
                        self.recomputeFindMatches()
                    }
                }

                await self.documentReview.refresh()
            }
        }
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
              let receipt = pendingViewReceipt,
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
        guard let receipt = pendingViewReceipt,
              receipt.token == token,
              receipt.documentID == docID,
              currentDocumentID == docID else {
            return
        }
        pendingViewReceipt = nil

        guard receipt.shouldMarkReadOnSuccess, let reviewInboxStore else {
            return
        }

        markReadTask = Task { [weak self] in
            guard let self else { return }
            // Reading a recovery prompt is not acceptance of either version.
            if self.loadedDocument?.format == .markdown {
                await self.sourceEditor.waitForDraftProbe()
                guard !Task.isCancelled, self.activeLoadToken == token,
                      self.currentDocumentID == docID, self.currentDocumentRevision == receipt.revision,
                      !self.sourceEditor.draftAndDiskDiverged,
                      !(self.currentDocumentComparison != nil && self.sourceEditor.hasRecoverableDraft) else { return }
            }
            do {
                let result = try await reviewInboxStore.markRead(
                    documentID: docID,
                    expectedRevision: receipt.revision,
                    sourceText: receipt.sourceText
                )
                switch result {
                case .applied:
                    await self.refreshReviewInboxFromStore()
                case .rejected(let rejection):
                    guard self.activeLoadToken == token,
                          self.currentDocumentID == docID,
                          self.currentDocumentRevision == receipt.revision else {
                        return
                    }
                    let rejectedStoreRevision: String?
                    switch rejection {
                    case .staleRevision(_, _, let currentRevision):
                        rejectedStoreRevision = currentRevision
                    case .unknownDocument, .documentUnavailable:
                        rejectedStoreRevision = nil
                    }
                    self.deferredReadReceipt = DeferredReadReceipt(
                        token: token,
                        documentID: docID,
                        revision: receipt.revision,
                        sourceText: receipt.sourceText,
                        rejectedStoreRevision: rejectedStoreRevision
                    )
                    if self.library(for: docID.libraryID) != nil && !self.scanningLibraryIDs.contains(docID.libraryID) {
                        _ = await self.changeMonitor.rescan(libraryID: docID.libraryID, forceFullHash: false)
                    }
                    await self.refreshReviewInboxFromStore()
                }
            } catch {
                CrashReporting.record(error, operation: "review_store.mark_read")
                self.reviewStoreErrorMessage = "Could not record read state: \(error.localizedDescription)"
                self.showBanner(self.reviewStoreErrorMessage!, kind: .warning)
            }
        }
    }

    public func jumpFromChangesView(lineNumber: Int, utf16Offset: Int?, comparedText: String? = nil) {
        isDocumentChangesPresented = false
        guard let loaded = loadedDocument, loaded.id == currentDocumentID else { return }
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

        if let rendered = renderedDocument {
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

    /// A reload can cancel a render and keep the previous one on screen, so
    /// compare what was rendered rather than what was last requested.
    private var canKeepRender: Bool {
        // The reader doesn't watch local images. Drawing the note again on the way back to Read picks up new
        // ones, including any replaced after a render already under way had read them.
        if renderedDocument?.hasEmbeddedFiles == true { return false }
        let layout = RenderLayout(width: effectiveRenderWidth, theme: activeThemeSnapshot)
        if isRenderingDocument { return activeRenderLayout == layout }
        guard let loadedDocument, currentRenderedDocument(for: loadedDocument) != nil else { return false }
        return renderedLayout == layout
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
        guard let loaded = loadedDocument, loaded.canRenderRichMarkdown, let ast = loaded.parsedDocument else {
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
        startRender(
            document: ast,
            outline: loaded.outline,
            snapshot: activeThemeSnapshot,
            width: effectiveRenderWidth,
            loadToken: activeLoadToken,
            pendingRemap: priorRemap
        )
    }

    private func clearRenderedDocument() {
        renderedDocument = nil
        renderedDocumentBinding = nil
    }

    private func startRender(
        document: DocumentNode,
        outline: [OutlineHeading],
        snapshot: ResolvedThemeSnapshot,
        width: CGFloat,
        loadToken: UInt64,
        pendingRemap: PendingReloadAnchorRemap?
    ) {
        renderTask?.cancel()
        activeRenderToken &+= 1
        let renderToken = activeRenderToken
        let scrollRevision = scrollRequestRevision
        isRenderingDocument = true
        let layout = RenderLayout(width: width, theme: snapshot)
        activeRenderLayout = layout
        let docID = currentDocumentID
        let renderDocumentID = docID ?? loadedDocument?.id
        let renderRevision = (loadedDocument?.id == renderDocumentID) ? loadedDocument?.contentRevision : nil
        let trace = CrashReporting.beginRender(byteCount: Int(loadedDocument?.fileSizeBytes ?? 0))

        let wiki = renderDocumentID.flatMap { id in library(for: id.libraryID).map { WikiLibrary(library: $0, source: id) } }
        if readerImages?.context != wiki {
            readerImages = wiki.map { context in
                WikiImages(context, watch: true) { [weak self] images in
                    guard let self, readerImages === images, currentDocumentID == context.source,
                          let live = library(for: context.library.id), WikiLibrary(library: live, source: context.source) == context,
                          !offlineLibraryIDs.contains(live.id) else { return }
                    reRenderPreservingAnchor()
                }
            }
        }
        let images = readerImages
        renderTask = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) {
                await MarkdownDocumentRenderer.render(
                    document: document,
                    outline: outline,
                    snapshot: snapshot,
                    contentWidth: width, images: images
                )
            }
            let rendered = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled,
                  let self,
                  self.activeLoadToken == loadToken,
                  self.activeRenderToken == renderToken,
                  self.currentDocumentID == docID else {
                trace?.finish(cancelled: true)
                return
            }
            guard self.loadedDocument?.id == renderDocumentID,
                  self.loadedDocument?.contentRevision == renderRevision else {
                trace?.finish(cancelled: true)
                self.isRenderingDocument = false
                return
            }
            trace?.finish(cancelled: false)
            // Width and theme changes can preserve every offset. A resolved embed can shift them.
            let keepFind = !self.showSourceView
                && (!self.findMatches.isEmpty || self.findScrollRevision != nil)
                && self.loadedDocument.flatMap { self.currentRenderedDocument(for: $0) }?
                .attributedString.string.utf8.elementsEqual(rendered.attributedString.string.utf8) == true
            if !self.showSourceView, !keepFind {
                self.clearFindMatches()
            }
            self.renderedDocument = rendered
            self.renderedLayout = layout
            // Scroll targets persist across revisions. Validate a requested
            // heading only on the first completed render of that navigation.
            if let request = self.pendingLinkHeading, request.token == loadToken {
                self.pendingLinkHeading = nil
                if let offset = self.resolveLinkHeading(request.heading, in: rendered) {
                    self.seedNavigationAnchor(at: offset, in: rendered)
                    self.pendingScrollTarget = .characterOffset(offset)
                    self.activeHeadingID = rendered.activeHeading(atCharacterOffset: offset)?.id
                }
            }
            if let check = self.pendingHeadingCheck, check.loadToken == loadToken {
                self.pendingHeadingCheck = nil
                if let heading = rendered.heading(forSlug: check.slug) {
                    self.seedNavigationAnchor(at: heading.range.location, in: rendered)
                } else {
                    self.showBanner(
                        Self.missingHeadingMessage(check.slug, hasOutline: !rendered.headings.isEmpty),
                        kind: .warning
                    )
                }
            }
            if let renderDocumentID, let renderRevision {
                self.renderedDocumentBinding = RenderedDocumentBinding(
                    documentID: renderDocumentID,
                    contentRevision: renderRevision,
                    attributedStringID: ObjectIdentifier(rendered.attributedString)
                )
            } else {
                self.renderedDocumentBinding = nil
            }
            self.isRenderingDocument = false

            if !self.showSourceView {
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
                } else if case .anchor(let anchor) = self.pendingScrollTarget {
                    let resolvedOffset = rendered.resolveCharacterOffset(for: anchor)
                    self.activeHeadingID = rendered.activeHeading(atCharacterOffset: resolvedOffset)?.id
                }
                // Carry an outstanding Find jump across a passive reflow only if
                // no newer scroll has already taken precedence.
                let preserveJump = keepFind && self.findTask != nil && self.findScrollRevision == self.scrollRequestRevision
                self.scrollRequestRevision += 1
                if preserveJump { self.findScrollRevision = self.scrollRequestRevision }
                self.revealSearchDestination(in: rendered)
            }

            if !self.showSourceView, !keepFind, self.isFindPresented, !self.findQuery.isEmpty {
                self.recomputeFindMatches()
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

    /// Live and Source use UTF-16 source coordinates. Record a bounded snippet
    /// only for the saved revision. Draft text belongs in the recovery store.
    func reportEditorReadingPosition(characterOffset: Int, scrollFraction: Double) {
        guard sourceEditor.isEditing, let id = currentDocumentID, sourceEditor.session.documentID == id else { return }
        let text = sourceEditor.text as NSString
        let start = min(max(0, characterOffset), text.length)
        let range = NSRange(location: start, length: min(80, text.length - start))
        let snippet = sourceEditor.session.hasUnsavedChanges ? "" : UTF16TextUtilities.safeSubstring(in: text, range: range)
        currentLiveAnchor = ReadingAnchor(snippet: snippet, characterOffset: start, scrollFraction: scrollFraction)
        currentLiveAnchor.coordinateSpace = .editor
        persistCurrentAnchor(for: id)
    }

    public func reportReadingPosition(characterOffset: Int, scrollFraction: Double) {
        guard let docID = currentDocumentID, !sourceEditor.isEditing, !isPresentingWhatsNew else { return }
        if pendingLivePreviewID == docID, currentLiveAnchor.coordinateSpace == .editor { return }
        if presentationMode == .richMarkdown, let rendered = renderedDocument {
            var anchor = rendered.makeReadingAnchor(atCharacterOffset: characterOffset, scrollFraction: scrollFraction)
            if let view = passageSelection.linkView, let layout = view.layoutManager,
               let revision = loadedDocument?.contentRevision, characterOffset < layout.textStorage?.length ?? 0,
               characterOffset >= 0 {
                let glyph = layout.glyphIndexForCharacter(at: characterOffset)
                let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                anchor.viewport = .init(revision: revision, length: rendered.attributedString.length,
                                        lineY: line.minY + view.textContainerOrigin.y - view.visibleRect.minY)
            }
            currentLiveAnchor = anchor
            activeHeadingID = rendered.activeHeading(atCharacterOffset: characterOffset)?.id
            persistCurrentAnchor(for: docID)
        } else if presentationMode.isSourceMode, let loaded = loadedDocument {
            let sourceSnapshot = AnchorDocumentSnapshot.source(text: loaded.sourceText, format: loaded.format)
            let anchor = sourceSnapshot.makeReadingAnchor(atUTF16Offset: characterOffset, scrollFraction: scrollFraction)
            currentLiveAnchor = anchor
            persistCurrentAnchor(for: docID)
        } else {
            currentLiveAnchor = ReadingAnchor(characterOffset: characterOffset, scrollFraction: scrollFraction)
            persistCurrentAnchor(for: docID)
        }
    }

    private func persistCurrentAnchor(for docID: DocumentID) {
        guard let idx = libraries.firstIndex(where: { $0.id == docID.libraryID }) else { return }
        if libraries[idx].readingPositions[docID.relativePath] != currentLiveAnchor {
            libraries[idx].readingPositions[docID.relativePath] = currentLiveAnchor
            scheduleSave()
        }
    }

    private func remapAnchorAcrossSourceModeToggle(enteringSourceMode: Bool) {
        if !isFindPresented { clearFindMatches() }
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

    @discardableResult
    public func toggleSourceView() -> Bool {
        let changed = presentationState.toggleSourceView(for: loadedDocument)
        if changed {
            remapAnchorAcrossSourceModeToggle(enteringSourceMode: showSourceView)
            if showSourceView, let docID = currentDocumentID {
                completeSuccessfulUserViewIfPending(for: docID, token: activeLoadToken)
            }
            if isFindPresented {
                recomputeFindMatches()
            }
        }
        return changed
    }

    @discardableResult
    public func setShowSourceView(_ showSource: Bool) -> Bool {
        let previous = showSourceView
        let accepted = presentationState.setShowSourceView(showSource, for: loadedDocument)
        if showSourceView != previous {
            remapAnchorAcrossSourceModeToggle(enteringSourceMode: showSourceView)
            if showSourceView, let docID = currentDocumentID {
                completeSuccessfulUserViewIfPending(for: docID, token: activeLoadToken)
            }
            if isFindPresented {
                recomputeFindMatches()
            }
        }
        return accepted
    }

    public func jumpToHeading(_ heading: OutlineHeading) {
        guard loadedDocument?.canRenderRichMarkdown == true else { return }
        cancelPendingOpen()
        if sourceEditor.isEditing {
            let headings = SourceHeadingExtractor.extractMarkdownHeadings(from: sourceEditor.text)
            guard let target = headings.first(where: { $0.index == heading.index && $0.title == heading.title })
                ?? headings.first(where: { $0.headingPath == heading.headingPath }) else {
                showBanner("This heading has changed. Save your edits to refresh the outline.", kind: .warning)
                return
            }
            activeHeadingID = heading.id
            let selection = EditorSelection(location: target.utf16Range.location)
            if sourceEditor.selection == selection {
                sourceEditor.readingPosition.reveal(selection)
            } else {
                sourceEditor.selection = selection
            }
            return
        }
        if showSourceView {
            _ = setShowSourceView(false)
        }
        pendingScrollTarget = .headingSlug(heading.slug)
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
        let stack = direction == .back ? backHistory : forwardHistory
        guard stack.count >= steps else { return }
        let entry = stack[stack.count - steps]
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

    /// Move the cursor only when the target is available. Repeated commands
    /// can pass a slow or failed entry without losing it on the return trip.
    private func commitHistory(_ direction: DocumentOpenRequest.Direction, entry: NavigationEntry, steps: Int) -> Bool {
        let stack = direction == .back ? backHistory : forwardHistory
        guard stack.count >= steps, stack[stack.count - steps] == entry else { return false }
        let skipped = stack.suffix(steps - 1).reversed()
        switch direction {
        case .back:
            backHistory.removeLast(steps)
            if let currentDocumentID { forwardHistory.append(navigationEntry(currentDocumentID)) }
            forwardHistory.append(contentsOf: skipped)
        case .forward:
            forwardHistory.removeLast(steps)
            if let currentDocumentID { backHistory.append(navigationEntry(currentDocumentID)) }
            backHistory.append(contentsOf: skipped)
        }
        return true
    }

    public func selectAdjacentDocument(offset: Int) {
        let attempted = pendingOpen ?? documentDownload?.request
        let cursor = attempted?.adjacent == true ? attempted?.id : pendingOpenID ?? currentDocumentID
        let recent = middlePane == .recentlyChanged
        let ids = recent ? recentFeed.map(\.documentID) : visibleDocuments.map(\.id)
        let index = cursor.flatMap { ids.firstIndex(of: $0) }.map { $0 + offset } ?? 0
        guard ids.indices.contains(index) else { return }
        startDocumentOpen(DocumentOpenRequest(id: ids[index], keepMiddlePane: recent, adjacent: true))
    }

    // MARK: - Find in Document

    public func openFind() {
        pendingFolderFocus?.cancel()
        focusedLibraryItem = nil
        if sourceEditor.isEditing {
            sourceEditor.find(.showFindPanel)
            return
        }
        isFindPresented = true
        recomputeFindMatches()
    }

    public func closeFind() {
        isFindPresented = false
        clearFindMatches()
    }

    public func clearFindMatches() {
        findTask?.cancel()
        findTask = nil
        findScrollRevision = nil
        pendingFindSteps = 0
        // Search results and backlinks also use range targets. Leave their jumps intact.
        if findTargetRevision == scrollRequestRevision, case .range = pendingScrollTarget {
            pendingScrollTarget = nil
        }
        findTargetRevision = nil
        guard !findMatches.isEmpty else { return }
        isBacklinkHighlight = false
        findMatches = []
        currentFindMatchIndex = 0
        findRevision += 1
    }

    public func updateFindQuery(_ query: String) {
        findQuery = query
        recomputeFindMatches()
    }

    public func toggleFindCaseSensitive() {
        findCaseSensitive.toggle()
        recomputeFindMatches()
    }

    public func recomputeFindMatches() {
        clearFindMatches()
        guard !findQuery.isEmpty, let loaded = loadedDocument else { return }
        let text: String
        if presentationMode == .richMarkdown {
            guard let rendered = currentRenderedDocument(for: loaded) else { return }
            text = rendered.attributedString.string
        } else {
            text = loaded.sourceText
        }

        let search = ReaderFind(text: text, query: findQuery, caseSensitive: findCaseSensitive)
        // Keep this revision even for a completed scan with zero results.
        findScrollRevision = scrollRequestRevision
        if text.utf8.count < 65536 {
            installFindMatches(search.matches())
            return
        }
        findTask = Task { [weak self, runReaderFind] in
            let matches = await runReaderFind(search)
            guard !Task.isCancelled, let self else { return }
            self.findTask = nil
            self.installFindMatches(matches)
        }
    }

    private func installFindMatches(_ matches: [NSRange]) {
        defer { pendingFindSteps = 0 }
        guard !matches.isEmpty else { return }
        findMatches = matches
        findRevision &+= 1
        navigateFind(by: pendingFindSteps, scroll: findScrollRevision == scrollRequestRevision)
    }

    public func nextFindMatch() {
        navigateFind(by: 1)
    }

    public func previousFindMatch() {
        navigateFind(by: -1)
    }

    private func navigateFind(by steps: Int, scroll: Bool = true) {
        if findTask != nil {
            findScrollRevision = scrollRequestRevision
            pendingFindSteps += steps
            return
        }
        let count = findMatches.count
        guard count > 0 else { return }
        currentFindMatchIndex = ((currentFindMatchIndex + steps) % count + count) % count
        if scroll {
            pendingScrollTarget = .range(findMatches[currentFindMatchIndex])
            scrollRequestRevision &+= 1
            findTargetRevision = scrollRequestRevision
        }
    }

    // MARK: - Appearance & Theme Actions

    public func updateSystemColorScheme(_ scheme: ThemeAppearance) {
        guard systemColorScheme != scheme else { return }
        systemColorScheme = scheme
        if appearance.mode == .system && livePreviewOverride == nil {
            reRenderPreservingAnchor()
        }
    }

    public func setAppearanceMode(_ mode: AppearanceMode) {
        guard appearance.mode != mode || livePreviewOverride != nil else { return }
        livePreviewOverride = nil
        appearance.mode = mode
        saveImmediately()
        reRenderPreservingAnchor()
    }

    public func selectTheme(id: String, for targetAppearance: ThemeAppearance) {
        guard let theme = ThemeCatalog.themes(for: targetAppearance, customThemes: appearance.customThemes)
            .first(where: { $0.id == id }) else { return }
        activateTheme(theme)
        saveImmediately()
        reRenderPreservingAnchor()
    }

    /// A direct choice should appear immediately, even when macOS is on the
    /// opposite side of the pair. Keep the other side for the next mode change.
    private func activateTheme(_ theme: ThemeDefinition) {
        livePreviewOverride = nil
        switch theme.appearance {
        case .light:
            appearance.selectedLightThemeID = theme.id
            appearance.mode = .light
        case .dark:
            appearance.selectedDarkThemeID = theme.id
            appearance.mode = .dark
        }
    }

    public func setExtendedPalette(_ enabled: Bool, for targetAppearance: ThemeAppearance) {
        switch targetAppearance {
        case .light:
            appearance.useExtendedLightPalette = enabled
        case .dark:
            appearance.useExtendedDarkPalette = enabled
        }
        saveImmediately()
        if effectiveAppearance == targetAppearance && livePreviewOverride == nil {
            reRenderPreservingAnchor()
        }
    }

    public func updateTypography(_ update: (inout ReadingTypographySettings) -> Void) {
        var next = appearance.typography
        update(&next)
        guard next != appearance.typography else { return }
        appearance.typography = next
        saveImmediately()
        reRenderPreservingAnchor()
    }

    public func saveCustomTheme(_ theme: ThemeDefinition, selectImmediately: Bool = true) {
        var custom = theme
        custom.group = .custom
        if let idx = appearance.customThemes.firstIndex(where: { $0.id == custom.id }) {
            appearance.customThemes[idx] = custom
        } else {
            appearance.customThemes.append(custom)
        }
        if selectImmediately { activateTheme(custom) }
        saveImmediately()
        if effectiveAppearance == custom.appearance && livePreviewOverride == nil {
            reRenderPreservingAnchor()
        }
    }

    public func duplicateTheme(_ source: ThemeDefinition) -> ThemeDefinition {
        let existingNames = ThemeCatalog.themes(for: source.appearance, customThemes: appearance.customThemes).map(\.name)
        let newName = ThemeCatalog.uniqueCustomName(basedOn: source.name, existingNames: existingNames)
        let copy = ThemeDefinition(
            id: "custom-\(UUID().uuidString.lowercased())",
            name: newName,
            appearance: source.appearance,
            group: .custom,
            basePaletteID: source.isBuiltIn ? source.id : source.basePaletteID,
            overrides: source.overrides,
            landscape: source.landscape
        )
        saveCustomTheme(copy, selectImmediately: false)
        return copy
    }

    public func deleteCustomTheme(id: String) {
        guard let target = appearance.customThemes.first(where: { $0.id == id }) else { return }
        appearance.customThemes.removeAll { $0.id == id }
        if appearance.selectedLightThemeID == id {
            appearance.selectedLightThemeID = ThemeCatalog.defaultThemeID(for: .light)
        }
        if appearance.selectedDarkThemeID == id {
            appearance.selectedDarkThemeID = ThemeCatalog.defaultThemeID(for: .dark)
        }
        saveImmediately()
        if effectiveAppearance == target.appearance {
            reRenderPreservingAnchor()
        }
    }

    public func resetAppearanceToDefaultPair() {
        appearance.resetToDefaultPair()
        livePreviewOverride = nil
        saveImmediately()
        reRenderPreservingAnchor()
        showBanner("Restored default theme pair (Paper / Midnight, System).", kind: .info)
    }

    public func beginLivePreview(theme: ThemeDefinition, useExtendedPalette: Bool) {
        let colors = ThemeCatalog.resolveColors(for: theme)
        livePreviewOverride = ResolvedThemeSnapshot(
            theme: theme,
            colors: colors,
            useExtendedPalette: useExtendedPalette,
            typography: appearance.typography
        )
        reRenderPreservingAnchor()
    }

    public func endLivePreview() {
        guard livePreviewOverride != nil else { return }
        livePreviewOverride = nil
        reRenderPreservingAnchor()
    }
}
