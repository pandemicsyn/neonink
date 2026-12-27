import AppKit
import NeonInkCore
import NeonInkKit
import NeonInkRendering
import Sparkle
import SwiftUI

@MainActor
final class NeonInkAppDelegate: NSObject, NSApplicationDelegate, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    let incomingFiles = FileOpenQueue()

    func application(_ application: NSApplication, open urls: [URL]) {
        incomingFiles.enqueue(urls)
    }

    static var pendingBootstrap: ((NeonInkAppDelegate) -> Void)?

    private var updates: SPUStandardUpdaterController?
    private var cachedAvailableUpdate: AvailableUpdateReminder?

    var onAvailableUpdateChange: ((AvailableUpdateReminder?) -> Void)? {
        didSet {
            onAvailableUpdateChange?(cachedAvailableUpdate)
        }
    }

    var onShowVersionHistory: (() -> Void)?

    private func setAvailableUpdate(_ reminder: AvailableUpdateReminder?) {
        cachedAvailableUpdate = reminder
        onAvailableUpdateChange?(reminder)
    }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        BetaUpdateSchedulePolicy.allowedChannels(infoDictionary: Bundle.main.infoDictionary ?? [:])
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        setAvailableUpdate(nil)
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        setAvailableUpdate(nil)
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        setAvailableUpdate(nil)
    }

    func updater(
        _ updater: SPUUpdater,
        didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
        error: (any Error)?
    ) {
        guard BetaUpdateSchedulePolicy.shouldRandomizeAfterCycle(
            updateCheck: updateCheck,
            error: error
        ) else {
            return
        }
        let info = Bundle.main.infoDictionary ?? [:]
        BetaUpdateSchedulePolicy.applyRandomizedIntervalIfEligible(
            isSignedBeta: BetaUpdateSchedulePolicy.isSignedBetaBuild(infoDictionary: info),
            automaticChecksEnabled: updater.automaticallyChecksForUpdates,
            defaults: .standard,
            applyInterval: { interval in
                updater.updateCheckInterval = interval
            }
        )
    }

    // MARK: - SPUStandardUserDriverDelegate

    nonisolated func standardUserDriverRequestsVersionDisplayer() -> (any SUVersionDisplay)? {
        AppVersionDisplay()
    }

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        update.isCriticalUpdate
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        let reminder = GentleUpdateReminderPolicy.nextReminder(
            handleShowingUpdate: handleShowingUpdate,
            version: update.displayVersionString,
            build: update.versionString
        )
        MainActor.assumeIsolated {
            self.setAvailableUpdate(reminder)
        }
    }

    nonisolated func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        MainActor.assumeIsolated {
            self.setAvailableUpdate(nil)
        }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        MainActor.assumeIsolated {
            self.setAvailableUpdate(nil)
        }
    }

    nonisolated func standardUserDriverShouldShowVersionHistory(for item: SUAppcastItem) -> Bool {
        true
    }

    nonisolated func standardUserDriverShowVersionHistory(for item: SUAppcastItem) {
        MainActor.assumeIsolated {
            self.onShowVersionHistory?()
        }
    }

    func checkForUpdates() {
        updates?.checkForUpdates(nil)
    }

    private var appearanceObservation: NSKeyValueObservation?
    var onSystemAppearanceChange: ((ThemeAppearance) -> Void)?
    var onShouldTerminate: (() -> NSApplication.TerminateReply)?
    var onWillTerminate: (() -> Void)?
    var shouldTerminateAfterLastWindowClosed: (() -> Bool)?
    var onReopen: ((Bool) -> Bool)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        CrashReporting.startIfEnabled()
        if Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil {
            let controller = SPUStandardUpdaterController(
                startingUpdater: false,
                updaterDelegate: self,
                userDriverDelegate: self
            )
            let info = Bundle.main.infoDictionary ?? [:]
            BetaUpdateSchedulePolicy.applyRandomizedIntervalIfEligible(
                isSignedBeta: BetaUpdateSchedulePolicy.isSignedBetaBuild(infoDictionary: info),
                automaticChecksEnabled: controller.updater.automaticallyChecksForUpdates,
                defaults: .standard,
                applyInterval: { interval in
                    UserDefaults.standard.set(
                        interval,
                        forKey: BetaUpdateSchedulePolicy.scheduledCheckIntervalKey
                    )
                }
            )
            controller.startUpdater()
            updates = controller
        }
        NSApp.setActivationPolicy(.regular)
        AppIcon.current.apply()
        NSApp.activate(ignoringOtherApps: true)
        // A window can be forced light or dark by a theme. Only the app's
        // inherited appearance represents macOS when switching back to System.
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] app, _ in
            DispatchQueue.main.async {
                let match = app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
                let detected: ThemeAppearance = (match == .darkAqua) ? .dark : .light
                self?.onSystemAppearanceChange?(detected)
            }
        }

        let bootstrap = Self.pendingBootstrap
        Self.pendingBootstrap = nil
        bootstrap?(self)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        onShouldTerminate?() ?? .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        shouldTerminateAfterLastWindowClosed?() ?? true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        onReopen?(flag) ?? true
    }
}

@main
struct NeonInkApp: App {
    @NSApplicationDelegateAdaptor(NeonInkAppDelegate.self) private var appDelegate
    @State private var store: AppStore
    @State private var coordinator: AppSceneCoordinator
    @State private var reviewDraftSession: ReviewInspectorDraftSession
    private let quitCoordinator: ReaderWorkspaceQuitCoordinator
    private let initialSettingsTab: NeonInkSettingsTab?

    init() {
        let args = ProcessInfo.processInfo.arguments
        let persistence: PersistenceStore
        if let idx = args.firstIndex(of: "--state-path"), args.indices.contains(idx + 1) {
            persistence = PersistenceStore(fileURL: URL(fileURLWithPath: args[idx + 1]))
        } else {
            persistence = PersistenceStore()
        }
        let createdStore = AppStore(persistence: persistence, autoLaunchRestore: true)
        createdStore.sourceEditor.session.startAutosaving()

        // Optional fixture launch helper: --add-library <path> (repeatable)
        var i = 0
        while i < args.count {
            if args[i] == "--add-library", args.indices.contains(i + 1) {
                let url = URL(fileURLWithPath: args[i + 1], isDirectory: true)
                _ = createdStore.addLibrary(url: url)
                i += 2
            } else {
                i += 1
            }
        }

        if let initialMiddlePane = AppLifecyclePolicy.parseInitialMiddlePane(arguments: args) {
            switch initialMiddlePane {
            case .documents:
                createdStore.middlePane = .documents
            case .search:
                createdStore.selectSearch()
            case .reviewInbox:
                createdStore.selectReviewInbox()
            case .recentlyChanged:
                createdStore.selectRecentlyChanged()
            }
        }

        let parsedInitialSettingsTab = AppLifecyclePolicy.parseInitialSettingsTab(arguments: args)
        let createdCoordinator = AppSceneCoordinator(
            selectedSettingsTab: parsedInitialSettingsTab ?? .reading
        )
        let createdReviewDraftSession = ReviewInspectorDraftSession()
        let createdQuitCoordinator = ReaderWorkspaceQuitCoordinator()

        _store = State(initialValue: createdStore)
        _coordinator = State(initialValue: createdCoordinator)
        _reviewDraftSession = State(initialValue: createdReviewDraftSession)
        quitCoordinator = createdQuitCoordinator
        initialSettingsTab = parsedInitialSettingsTab

        NeonInkAppDelegate.pendingBootstrap = { delegate in
            Self.configureDelegate(
                delegate,
                store: createdStore,
                coordinator: createdCoordinator,
                quitCoordinator: createdQuitCoordinator
            )
        }
    }

    var body: some Scene {
        Window("Neon Ink", id: NeonInkSceneID.mainWindow) {
            MainContentView(
                store: store,
                coordinator: coordinator,
                initialSettingsTab: initialSettingsTab,
                reviewDraftSession: reviewDraftSession,
                onEnsureDelegateConfigured: {
                    Self.configureDelegate(
                        appDelegate,
                        store: store,
                        coordinator: coordinator,
                        quitCoordinator: quitCoordinator
                    )
                }
            )
            .preferredColorScheme(store.preferredSwiftUIColorScheme)
        }
        .defaultSize(width: 1240, height: 800)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            NeonInkCommands(
                store: store,
                coordinator: coordinator,
                checkForUpdates: { appDelegate.checkForUpdates() }
            )
        }

        Settings {
            NeonInkSettingsView(
                store: store,
                coordinator: coordinator
            )
        }

        MenuBarExtra(isInserted: .constant(store.agentServer.enabled)) {
            AgentMenuBarContent(
                store: store,
                coordinator: coordinator
            )
        } label: {
            AgentMenuBarLabel(
                store: store,
                coordinator: coordinator
            )
        }
        .menuBarExtraStyle(.menu)
    }

    @MainActor
    private static func configureDelegate(
        _ delegate: NeonInkAppDelegate,
        store: AppStore,
        coordinator: AppSceneCoordinator,
        quitCoordinator: ReaderWorkspaceQuitCoordinator
    ) {
        coordinator.installFileOpens(delegate.incomingFiles, store: store)
        delegate.onSystemAppearanceChange = { detected in
            store.themes.updateSystemColorScheme(detected)
        }
        delegate.onAvailableUpdateChange = { reminder in
            store.availableUpdate = reminder
        }
        delegate.onShowVersionHistory = {
            NSApp.activate(ignoringOtherApps: true)
            _ = coordinator.openMainWindow()
            store.openWhatsNew()
        }
        store.onOpenAvailableUpdate = { [weak delegate] in
            delegate?.checkForUpdates()
        }
        delegate.shouldTerminateAfterLastWindowClosed = {
            store.noteDrafts.park()
            let willTerminate = !store.agentServer.enabled
            if !willTerminate, store.needsWorkspaceDraftFlush {
                quitCoordinator.scheduleWindowCloseDraftFlush(
                    flush: {
                        await store.flushWorkspaceDrafts()
                    },
                    onFailure: {
                        store.showBanner(
                            ReaderWorkspaceCopy.draftFlushFailedWindowCloseMessage,
                            kind: .warning
                        )
                        NSApp.activate(ignoringOtherApps: true)
                        _ = coordinator.openMainWindow()
                    }
                )
            }
            return willTerminate
        }
        delegate.onReopen = { hasVisibleWindows in
            guard !hasVisibleWindows else {
                return true
            }
            NSApp.activate(ignoringOtherApps: true)
            return !coordinator.openMainWindow()
        }
        delegate.onShouldTerminate = {
            guard coordinator.files.canQuit() else { return .terminateCancel }
            coordinator.files.quitting = true
            let reply = quitCoordinator.handleApplicationShouldTerminate(
                sceneCoordinator: coordinator,
                needsDraftFlush: store.needsWorkspaceDraftFlush,
                isDraftFlushCurrent: { store.workspaceDraftFlushIsCurrent },
                flushDraft: {
                    await store.flushWorkspaceDrafts()
                },
                onDraftFlushFailed: {
                    store.showBanner(
                        ReaderWorkspaceCopy.draftFlushFailedQuitMessage,
                        kind: .warning
                    )
                    NSApp.activate(ignoringOtherApps: true)
                    _ = coordinator.openMainWindow()
                },
                prepareShutdown: {
                    store.agentServer.prepareToQuit()
                    let needsLibraryCleanup = store.hasPendingLibraryRemovalCleanup
                    let busy = store.agentServer.isBusy || store.agentServer.isStopping
                    return AppLifecyclePolicy.shouldDeferTermination(
                        hasPendingLibraryRemovalCleanup: needsLibraryCleanup,
                        agentServerIsRunning: store.agentServer.isRunning,
                        agentServerIsBusy: busy
                    )
                },
                runShutdownCleanup: {
                    let needsLibraryCleanup = store.hasPendingLibraryRemovalCleanup
                    let busy = store.agentServer.isBusy || store.agentServer.isStopping
                    let needsAgentShutdown = store.agentServer.isRunning || busy
                    let shutdownTask: Task<Void, Never>? = needsAgentShutdown
                        ? Task { @MainActor in await store.agentServer.shutdown() }
                        : nil
                    let libraryTask: Task<Void, Never>? = needsLibraryCleanup
                        ? Task { @MainActor in await store.flushPendingLibraryRemovalCleanup() }
                        : nil
                    await shutdownTask?.value
                    await libraryTask?.value
                },
                reply: { shouldTerminate in
                    if !shouldTerminate { coordinator.files.quitting = false }
                    NSApp.reply(toApplicationShouldTerminate: shouldTerminate)
                }
            )
            if reply == .terminateCancel { coordinator.files.quitting = false }
            return reply
        }
        delegate.onWillTerminate = {
            store.saveImmediately()
            store.shutdownMonitoring()
        }
        store.themes.updateSystemColorScheme(AppStore.detectSystemAppearance())
        coordinator.startAgentServiceOnce {
            await store.agentServer.startIfEnabled()
        }
    }
}

struct NeonInkCommands: Commands {
    @FocusedValue(\.researchQueryFocused) private var researchQueryFocused
    @FocusedValue(\.nameFilterActive) private var nameFilterActive
    @FocusedValue(\.favoriteTarget) private var favoriteTarget
    @FocusedValue(\.libraryTarget) private var itemTarget
    @FocusedValue(\.changeNavigation) private var changes
    let store: AppStore
    let coordinator: AppSceneCoordinator
    let checkForUpdates: () -> Void

    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Neon Ink") {
                NSApp.orderFrontStandardAboutPanel(options: AppVersionDisplay().aboutPanelOptions)
            }
        }

        CommandGroup(after: .appInfo) {
            if let availableUpdate = store.availableUpdate {
                Button(availableUpdate.menuBarTitle) { checkForUpdates() }
            } else if Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil {
                Button("Check for Updates…") { checkForUpdates() }
            }
        }

        CommandGroup(replacing: .help) {
            Button("What’s New") {
                openMainReaderWindow()
                store.openWhatsNew()
            }
        }

        CommandGroup(after: .appSettings) {
            Button("Agent Settings…") {
                openSettingsTab(.agents)
            }
        }

        CommandGroup(replacing: .newItem) {
            Group {
                Button("New Note") { openMainReaderWindow(); store.beginCreation(.note) }
                    .keyboardShortcut("n")
                Button("Collect…") { openMainReaderWindow(); store.presentCollect() }
                    .keyboardShortcut("l", modifiers: [.command, .option])
                    .disabled(!store.canCollect)
                Button("New Folder") { openMainReaderWindow(); store.beginCreation(.folder) }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(!store.canBeginCreation)
            }
            .disabled(store.collectDraft != nil || store.creation != nil || store.organizingItem)
            Divider()
            Group {
                Button("Open…") { coordinator.chooseMarkdown() }
                    .keyboardShortcut("o")
                Button("Add Library…") {
                    openMainReaderWindow()
                    store.presentAddLibraryPanel()
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])

                Button("Open Obsidian Vault…") {
                    openMainReaderWindow()
                    store.showsVaultImport = true
                }

                Button("Import from Bear…") {
                    openMainReaderWindow()
                    store.showsBearImport = true
                }

                Button("Open STL Model…") {
                    openMainReaderWindow()
                    store.presentOpenSTLPanel()
                }

                Button("Quick Open…") {
                    openMainReaderWindow()
                    store.quickOpen()
                }
                .keyboardShortcut("k", modifiers: .command)

                Button("Browse Tags…") {
                    openMainReaderWindow()
                    store.showsTagBrowser = true
                }

                Button("Search Text…") {
                    store.isDistractionFree = false
                    store.startTextSearch(filterFocused: nameFilterActive == true)
                    coordinator.requestedPaneFocus = .search
                    openMainReaderWindow()
                }
                .keyboardShortcut("f", modifiers: [.command, .option])

                Divider()
            }
            .disabled(store.collectDraft != nil)
            Button("Refresh Libraries") {
                store.refreshAllLibraries()
            }
            .keyboardShortcut("r", modifiers: .command)

            Button("Rebuild Search") {
                store.rebuildSearchIndex()
            }
            .disabled(store.libraries.isEmpty || store.isRebuildingSearchIndex)
        }

        CommandGroup(replacing: .saveItem) {
            Button("Close Window") { NSApp.keyWindow?.performClose(nil) }
                .keyboardShortcut("w")

            Button("Save") {
                if let file = coordinator.files.key { file.save() }
                else if let draft = store.noteDrafts.active { Task { await store.saveNote(draft) } }
                else { store.sourceEditor.save() }
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(coordinator.files.key == nil && store.collectDraft != nil)
            .disabled(
                coordinator.files.key.map { !$0.paneState.isStandardSaveEnabled } ??
                    store.noteDrafts.active.map { $0.saving } ??
                    !(store.sourceEditor.isEditing && (store.sourceEditor.paneState?.isStandardSaveEnabled ?? false))
            )
        }

        CommandGroup(before: .undoRedo) {
            if coordinator.files.key == nil, itemTarget != nil, store.ownsTrashUndo {
                Button("Undo Move to Trash") { if store.ownsTrashUndo { store.undoTrash() } }
                    .keyboardShortcut("z")
            }
        }

        CommandGroup(after: .textEditing) {
            Divider()
            if let file = coordinator.files.key {
                Button("Find in Document…") { file.find() }.keyboardShortcut("f")
                Button("Find Next") { file.find(.nextMatch) }.keyboardShortcut("g")
                Button("Find Previous") { file.find(.previousMatch) }.keyboardShortcut("g", modifiers: [.command, .shift])
            } else if store.noteDrafts.active == nil {
                Button("Find in Document…") {
                    openMainReaderWindow()
                    store.openFind()
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(store.loadedDocument == nil || store.sourceEditor.paneState?.conflict != nil)

                Button("Find Next") {
                    if store.sourceEditor.isEditing { store.sourceEditor.find(.next) } else { store.find.next() }
                }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(store.sourceEditor.isEditing ? store.sourceEditor.paneState?.conflict != nil : !store.find.canNavigate)

                Button("Find Previous") {
                    if store.sourceEditor.isEditing { store.sourceEditor.find(.previous) } else { store.find.previous() }
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(store.sourceEditor.isEditing ? store.sourceEditor.paneState?.conflict != nil : !store.find.canNavigate)
            }
        }

        CommandMenu("Library") {
            if coordinator.files.key == nil && store.collectDraft == nil {
                let favorite = favoriteTarget.map(store.isFavorite) ?? false
                Button(favorite ? "Remove from Favorites" : "Add to Favorites", systemImage: favorite ? "star.slash" : "star") {
                    if let id = favoriteTarget, id == store.activeFavoriteTarget { store.toggleFavorite(id) }
                }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(favoriteTarget == nil)
                Divider()
                // Read the store directly. A scene value can stay empty after a
                // sheet or alert closes, although the row still has focus.
                if let id = store.focusedCollection {
                    CollectionCommands(store: store, id: id)
                    Divider()
                } else if let itemTarget, store.noteDrafts.active == nil {
                    LibraryItemActions(store: store, target: itemTarget, requiresFocus: true)
                    Divider()
                }
                Button("Undo Move to Trash") { store.undoTrash() }
                    .disabled(store.lastTrashedItem == nil || store.organizingItem)
                Divider()
                if let id = store.documentScope.libraryID, let library = store.library(for: id) {
                    LibraryActions(store: store, library: library)
                } else {
                    Button("Choose a Library in the Sidebar") {}.disabled(true)
                }
            }
        }
        CommandMenu("Navigate") {
            Button("Back") {
                openMainReaderWindow()
                store.goBack()
            }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(!store.canGoBack)

            Button("Forward") {
                openMainReaderWindow()
                store.goForward()
            }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(!store.canGoForward)

            Divider()

            Button("Previous Document") {
                openMainReaderWindow()
                store.selectAdjacentDocument(offset: -1)
            }
            .keyboardShortcut(.upArrow, modifiers: [.command, .option])

            Button("Next Document") {
                openMainReaderWindow()
                store.selectAdjacentDocument(offset: 1)
            }
            .keyboardShortcut(.downArrow, modifiers: [.command, .option])

            Divider()

            Button("Documents") {
                coordinator.showPane(.documents, in: store)
                openMainReaderWindow()
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])

            Button("Inbox") {
                coordinator.showPane(.reviewInbox, in: store)
                openMainReaderWindow()
            }
            .keyboardShortcut("i", modifiers: [.command, .shift])

            Button("Recently Changed") {
                coordinator.showPane(.recentlyChanged, in: store)
                openMainReaderWindow()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])

            if let file = coordinator.files.key {
                Button(file.session.isOpen ? "Return to Reader" : "Edit Markdown Source") {
                    Task { if file.session.isOpen { await file.read() } else { await file.edit() } }
                }.keyboardShortcut("e", modifiers: [.command, .option])
            } else if store.noteDrafts.active == nil {
                Button("Previous Change") { changes?.previous() }
                    .keyboardShortcut("[", modifiers: [.option, .command]).disabled(changes == nil)
                Button("Next Change") { changes?.next() }
                    .keyboardShortcut("]", modifiers: [.option, .command]).disabled(changes == nil)

                Button("Compare with Last Read Version") {
                    openMainReaderWindow()
                    store.isDocumentChangesPresented = true
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(store.collectDraft != nil || !store.canCompareCurrentDocumentChanges)

                Divider()

                Button(store.passageResearch != nil || (store.showOutline && !store.isDistractionFree) ? "Hide Inspector" : "Show Inspector") {
                    openMainReaderWindow()
                    Self.performToggleInspectorCommand(on: store)
                }
                .keyboardShortcut("o", modifiers: [.command, .option])

                Button("Show Outline") {
                    openMainReaderWindow()
                    store.selectInspector(.outline, pin: true)
                }
                .disabled(store.currentDocumentID == nil)

                Button("Show Backlinks") {
                    openMainReaderWindow()
                    Self.performShowBacklinksCommand(on: store)
                }
                .keyboardShortcut("b", modifiers: [.command, .option])
                .disabled(store.currentDocumentID == nil)

                Button("Show Review") {
                    openMainReaderWindow()
                    Self.performShowReviewCommand(on: store)
                }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(store.currentDocumentID == nil)

                Button("Research Selection…") { store.researchSelection() }
                    .keyboardShortcut("r", modifiers: [.command, .control])
                    .disabled(!store.canResearchSelection)
                Button("Highlight Selection") { store.passageSelection.requestSelectionAction(.highlight) }
                    .keyboardShortcut("h", modifiers: [.command, .shift])
                    .disabled(store.currentDocumentID == nil || store.sourceEditor.isEditing || !store.passageSelection.hasActionableSelection)
                Button("Comment on Selection…") { store.passageSelection.requestSelectionAction(.sharedComment) }
                    .disabled(store.currentDocumentID == nil || store.sourceEditor.isEditing || !store.passageSelection.hasActionableSelection)
                Button("Add Private Note…") {
                    openMainReaderWindow()
                    Self.performAnnotateSelectionInReviewCommand(on: store)
                }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(
                    store.currentDocumentID == nil
                        || store.sourceEditor.isEditing
                        || !store.passageSelection.hasActionableSelection
                )

                Divider()

                Button(store.sourceEditor.isEditing ? "Return to Reader" : "Edit in Live Preview") {
                    openMainReaderWindow()
                    if store.sourceEditor.isEditing {
                        store.sourceEditor.returnToReader()
                    } else {
                        store.sourceEditor.beginEditing()
                    }
                }
                .keyboardShortcut("e", modifiers: [.command, .option])
                .disabled(
                    store.sourceEditor.isEditing
                        ? !(store.sourceEditor.paneState?.canReturnToReader ?? true)
                        : (!store.sourceEditor.canBeginEditing || store.loadedDocument?.format == .html)
                )

                ResearchReturnCommand(submit: researchQueryFocused == true ? { store.submitResearch() } : nil, editing: store.sourceEditor.isEditing,
                                      canReturn: store.sourceEditor.paneState?.canReturnToReader ?? true) {
                    store.sourceEditor.returnToReader()
                }

                if store.sourceEditor.isEditing {
                    Button(store.sourceEditor.mode == .live ? "Edit Markdown Source" : "Edit in Live Preview") {
                        store.sourceEditor.selectMode(store.sourceEditor.mode == .live ? .source : .live)
                    }
                    .keyboardShortcut("u", modifiers: [.command, .option])
                    .disabled(store.sourceEditor.paneState?.conflict != nil)
                } else {
                    Button(store.showSourceView ? "Show Formatted Document" : "Show Source") {
                        openMainReaderWindow()
                        store.toggleSourceView()
                    }
                    .keyboardShortcut("u", modifiers: [.command, .option])
                    .disabled(!store.canToggleSourceView)
                }
            }
        }

        CommandGroup(after: .help) {
            Button("Keyboard Shortcuts") {
                openMainReaderWindow()
                store.showsKeyboardHelp = true
            }.disabled(store.collectDraft != nil)
        }

        CommandGroup(after: .toolbar) {
            let folds = coordinator.files.key?.folds ?? store.folds
            let covered = coordinator.files.key == nil && store.passageResearch != nil
            if coordinator.files.key == nil, store.sourceEditor.mode == .live, let model = folds.model, !model.regions.isEmpty {
                Button("Fold or Unfold Section") { store.sourceEditor.readingPosition.view?.folding?.performFold(.current) }
                    .keyboardShortcut("f", modifiers: [.command, .option, .control])
                    .disabled(covered)
                Button("Fold All") { store.sourceEditor.readingPosition.view?.folding?.performFold(.all) }
                    .disabled(covered)
                Button("Unfold All") { store.sourceEditor.readingPosition.view?.folding?.performFold(.none) }
                    .disabled(covered || folds.closed.isEmpty)
                Divider()
            } else if let model = folds.model, !model.regions.isEmpty, folds.reader != nil {
                Button("Fold or Unfold Section") { folds.reader?.performFold(.current) }
                    .keyboardShortcut("f", modifiers: [.command, .option, .control])
                    .disabled(covered)
                Button("Fold All") { folds.reader?.performFold(.all) }
                    .disabled(covered || folds.closed.count == model.regions.count)
                Button("Unfold All") { folds.reader?.performFold(.none) }
                    .disabled(covered || folds.closed.isEmpty)
                Divider()
            }
            Button(store.isDistractionFree ? "Exit Focus" : "Enter Focus") {
                openMainReaderWindow()
                store.isDistractionFree.toggle()
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(store.currentDocumentID == nil)
        }
    }

    @MainActor
    static func performToggleInspectorCommand(on store: AppStore) {
        if store.passageResearch != nil {
            store.closeResearch()
            return
        }
        if store.isDistractionFree || !store.showOutline {
            store.selectInspector(store.selectedInspectorTab, pin: true)
        } else {
            store.hideInspector()
        }
    }

    @MainActor
    static func performShowBacklinksCommand(on store: AppStore) {
        store.selectInspector(.backlinks, pin: true)
    }

    @MainActor
    static func performShowReviewCommand(on store: AppStore) {
        store.selectInspector(.review, pin: true)
    }

    @MainActor
    static func performAnnotateSelectionInReviewCommand(on store: AppStore) {
        store.isDistractionFree = false
        store.showOutline = true
        store.selectedInspectorTab = .review
        _ = store.passageSelection.requestSelectionAction(.privateNote)
    }

    private func openMainReaderWindow() {
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: NeonInkSceneID.mainWindow)
    }

    private func openSettingsTab(_ tab: NeonInkSettingsTab) {
        coordinator.selectedSettingsTab = tab
        NSApp.activate(ignoringOtherApps: true)
        openSettings()
    }
}

/// Consume a command once its destination is mounted. Repeating the same
/// command after reading a document must return focus to the same pane.
private struct PaneFocus: ViewModifier {
    @Environment(AppSceneCoordinator.self) private var coordinator: AppSceneCoordinator?
    let pane: WorkspaceMiddlePane
    let focus: FocusState<Bool>.Binding

    func body(content: Content) -> some View {
        content.focused(focus)
            .task(id: coordinator?.requestedPaneFocus) {
                guard let coordinator, coordinator.requestedPaneFocus == pane, !Task.isCancelled else { return }
                focus.wrappedValue = true
                coordinator.requestedPaneFocus = nil
            }
    }
}

extension View {
    func paneFocus(_ pane: WorkspaceMiddlePane, _ focus: FocusState<Bool>.Binding) -> some View {
        modifier(PaneFocus(pane: pane, focus: focus))
    }
}

/// SwiftUI can retain a key handler across view updates. Keep the selection
/// and its current rows together so a refresh cannot open an old filename.
@MainActor @Observable
final class DocumentListSelection<Row> {
    var index = 0
    @ObservationIgnored var rows: [Row] = []
    @ObservationIgnored var hasInitialSelection = false
}

extension DocumentListSelection where Row: Equatable {
    func update(_ newRows: [Row], sameIdentity: (Row, Row) -> Bool = (==)) {
        let former = rows.indices.contains(index) ? rows[index] : nil
        rows = newRows
        index = former.flatMap { previous in newRows.firstIndex { sameIdentity($0, previous) } }
            ?? M2KeyboardNavigation.clampedIndex(index, count: newRows.count) ?? 0
    }
}

/// Return and the arrow keys belong to the list only when it has focus itself.
/// SwiftUI also reports a focusable parent as focused for buttons inside it.
struct DocumentListKeyHandler<Row: Equatable>: ViewModifier {
    let pane: WorkspaceMiddlePane
    let rows: [Row]
    let selection: DocumentListSelection<Row>
    var sameIdentity: (Row, Row) -> Bool = (==)
    let open: (Row) -> Bool
    @FocusState private var isListFocused: Bool
    @FocusState private var isControlFocused: Bool

    func body(content: Content) -> some View {
        content
            .focused($isControlFocused)
            .focusable()
            .paneFocus(pane, $isListFocused)
            .onChange(of: rows, initial: true) { _, currentRows in
                selection.update(currentRows, sameIdentity: sameIdentity)
            }
            .onKeyPress(keys: [.upArrow, .downArrow, .return]) { press in
                // SwiftUI routes these events down the focused path. While AppKit
                // hands off the first responder, the list binding can still be false.
                guard !isControlFocused,
                      press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty,
                      let index = M2KeyboardNavigation.clampedIndex(selection.index, count: selection.rows.count) else {
                    return .ignored
                }
                if press.key == .return {
                    return press.phase == .down && open(selection.rows[index]) ? .handled : .ignored
                }
                selection.index = M2KeyboardNavigation.movedIndex(
                    current: index, delta: press.key == .upArrow ? -1 : 1, count: selection.rows.count
                )
                return .handled
            }
    }
}

/// Make space for the inspector without losing a manually hidden sidebar.
struct WorkspaceColumns {
    var visibility: NavigationSplitViewVisibility = .automatic
    private var prior: NavigationSplitViewVisibility?

    private var beforeResearch: NavigationSplitViewVisibility?

    private var researchRequested = false

    mutating func reserveResearchSpace(_ reserve: Bool) {
        researchRequested = reserve
        guard beforeCreation == nil else { return }
        if reserve {
            if beforeResearch == nil { beforeResearch = visibility }
            visibility = .detailOnly
        } else if let beforeResearch {
            if visibility == .detailOnly { visibility = beforeResearch }
            self.beforeResearch = nil
        }
    }

    private var beforeCreation: NavigationSplitViewVisibility?

    mutating func reserveInspectorSpace(_ reserve: Bool, creating: Bool = false) {
        if let beforeResearch, visibility == .detailOnly {
            self.beforeResearch = nil
            visibility = beforeResearch
            reserveInspectorSpace(reserve, creating: creating)
            if !creating { reserveResearchSpace(true) }
            return
        }
        if creating {
            if beforeCreation == nil { beforeCreation = visibility }
            visibility = .all
            return
        }
        if let beforeCreation {
            visibility = beforeCreation
            self.beforeCreation = nil
            if researchRequested {
                reserveInspectorSpace(reserve)
                reserveResearchSpace(true)
                return
            }
        }
        if reserve {
            guard prior == nil, visibility == .automatic || visibility == .all else { return }
            prior = visibility
            visibility = .doubleColumn
        } else if let prior {
            if visibility == .doubleColumn { visibility = prior }
            self.prior = nil
        }
    }
}

struct MainContentView: View {
    @Bindable var store: AppStore
    let coordinator: AppSceneCoordinator
    let initialSettingsTab: NeonInkSettingsTab?
    let reviewDraftSession: ReviewInspectorDraftSession
    let onEnsureDelegateConfigured: () -> Void

    @State private var columns = WorkspaceColumns()
    @State private var isNarrow = false
    @State private var workspaceWidth: CGFloat = 0
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    @ViewBuilder private var workspace: some View {
        let colors = store.activeColors

        Group {
            if store.libraries.isEmpty && store.noteDrafts.items.isEmpty && !store.isSearchSelected && store.currentDocumentID == nil {
                WelcomeView(store: store)
            } else if store.isDistractionFree {
                ReaderContainerView(store: store, reviewDraftSession: reviewDraftSession)
            } else {
                NavigationSplitView(columnVisibility: $columns.visibility) {
                    SidebarView(store: store)
                        .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 320)
                } content: {
                    switch store.middlePane {
                    case .search:
                        FullTextSearchView(
                            query: Binding(
                                get: { store.searchQuery },
                                set: { store.updateSearchQuery($0) }
                            ),
                            scope: Binding(
                                get: { store.searchScope },
                                set: { store.updateSearchScope($0) }
                            ),
                            libraries: store.searchLibraryOptions,
                            state: store.searchState,
                            selectedDocumentID: store.currentDocumentID,
                            colors: colors,
                            onOpenResult: { item in
                                store.openSearchResult(item)
                            },
                            onRequestRebuildIndex: {
                                store.rebuildSearchIndex()
                            },
                            onDismiss: {
                                store.closeSearch()
                                coordinator.requestedPaneFocus = store.middlePane
                            }
                        )
                        .navigationSplitViewColumnWidth(min: 260, ideal: 320, max: 440)

                    case .reviewInbox:
                        ReviewInboxView(
                            entries: store.reviewInboxEntries,
                            filter: $store.reviewInboxFilter,
                            libraries: store.searchLibraryOptions,
                            scope: $store.reviewInboxScope,
                            selectedDocumentID: store.currentDocumentID,
                            hasConnectedLibraries: !store.libraries.isEmpty,
                            baselineEstablished: store.reviewBaselineEstablished,
                            isRefreshing: store.isRefreshingReviewInbox,
                            errorMessage: store.reviewStoreErrorMessage,
                            colors: colors,
                            onOpenDocument: { entry in
                                store.openDocument(
                                    entry.documentID,
                                    recordHistory: true,
                                    keepMiddlePane: true
                                )
                            },
                            onMarkReviewed: { entry in
                                store.markInboxEntryReviewed(entry)
                            },
                            onReopenReview: { entry in
                                store.reopenInboxEntryReview(entry)
                            },
                            onMarkEntriesReviewed: { entries in
                                store.markInboxEntriesReviewed(entries)
                            },
                            onRefresh: {
                                store.refreshReviewInbox()
                            },
                            onReconnectLibrary: { libraryID in
                                store.presentReconnectPanel(for: libraryID)
                            }
                        )
                        .navigationSplitViewColumnWidth(min: 260, ideal: 310, max: 420)

                    case .recentlyChanged:
                        RecentlyChangedView(
                            items: store.recentFeed,
                            libraries: store.searchLibraryOptions,
                            scope: Binding(
                                get: { store.recentChanges.scope },
                                set: { store.recentChanges.scope = $0 }
                            ),
                            selectedDocumentID: store.currentDocumentID,
                            scanningLibraryIDs: store.scanningLibraryIDs,
                            isLoading: store.recentChanges.isLoading,
                            colors: colors,
                            onOpenDocument: { item in
                                store.openRecentlyChangedItem(item)
                            },
                            onAddLibrary: {
                                store.presentAddLibraryPanel()
                            },
                            onReconnectLibrary: { libraryID in
                                store.presentReconnectPanel(for: libraryID)
                            },
                            onRefresh: {
                                store.refreshAllLibraries()
                            }
                        )
                        .navigationSplitViewColumnWidth(min: 250, ideal: 300, max: 400)

                    case .documents:
                        DocumentListView(store: store)
                            .navigationSplitViewColumnWidth(min: 230, ideal: 280, max: 380)
                    }
                } detail: {
                    ReaderContainerView(
                        store: store,
                        reviewDraftSession: reviewDraftSession
                    )
                }
                .navigationSplitViewStyle(.balanced)
                .environment(coordinator)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                    workspaceWidth = width
                    isNarrow = width < 1_100
                }
                .onChange(of: store.passageResearch != nil && workspaceWidth < 1_320, initial: true) { _, reserve in
                    columns.reserveResearchSpace(reserve)
                }
                .onChange(of: isNarrow && store.showOutline && store.currentDocumentID != nil, initial: true) { _, reserve in
                    columns.reserveInspectorSpace(reserve, creating: store.creation != nil)
                }
                .onChange(of: store.creation?.id, initial: true) { _, id in
                    columns.reserveInspectorSpace(isNarrow && store.showOutline && store.currentDocumentID != nil, creating: id != nil)
                }
            }
        }
        .modifier(LibraryPrompts(store: store))
        .modifier(FolderParentPicker(store: store))
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await store.noteDrafts.retryRecovery() }
        }
        .alert("Open this Markdown file?", isPresented: Binding(
            get: { coordinator.files.pendingLink != nil },
            set: { if !$0 { coordinator.files.pendingLink = nil } }
        ), presenting: coordinator.files.pendingLink) { request in
            Button("Cancel", role: .cancel) {}
            Button("Open File") { Task { await coordinator.openApprovedLink(request) } }
        } message: { request in
            Text(verbatim: "This link points outside your libraries. Only this file will open.\n\n\(request.url.path)")
        }
        .sheet(item: Binding(
            get: { store.noteDrafts.launchNotice },
            set: { if $0 == nil { store.noteDrafts.launchNotice = nil } }
        )) { notice in
            DraftRecoveryNoticeSheet(notice: notice) {
                store.noteDrafts.launchNotice = nil
            }
        }
        .background(ItemReaderWindow(store: store).frame(width: 0, height: 0))
        .focusedSceneValue(\.favoriteTarget, store.activeFavoriteTarget)
        .focusedSceneValue(\.libraryTarget, store.focusedLibraryItem)
        .environment(store)
        .environment(coordinator)
        .background(colors.windowBackground.swiftUIColor)
        .onAppear {
            onEnsureDelegateConfigured()
            coordinator.registerMainWindow { [openWindow] in
                openWindow(id: NeonInkSceneID.mainWindow)
            }
            if store.requestsPrivacySettings {
                presentSettings(tab: .privacy)
                store.requestsPrivacySettings = false
            }
            if store.requestsAppearanceSettings {
                presentSettings(tab: .appearance)
                store.requestsAppearanceSettings = false
            }
            if let tab = coordinator.consumeInitialSettingsTabIfNeeded(initialSettingsTab) {
                Task { @MainActor in
                    presentSettings(tab: tab)
                }
            }
        }
        .onChange(of: store.requestsPrivacySettings) { _, isPresented in
            guard isPresented else { return }
            presentSettings(tab: .privacy)
            store.requestsPrivacySettings = false
        }
        .onChange(of: store.requestsAppearanceSettings) { _, isPresented in
            guard isPresented else { return }
            presentSettings(tab: .appearance)
            store.requestsAppearanceSettings = false
        }
    }

    var body: some View {
        workspace.sheet(isPresented: $store.showsVaultImport) {
            ObsidianVaultImportView(store: store)
                .preferredColorScheme(store.preferredSwiftUIColorScheme)
        }
        .sheet(item: $store.collectDraft) { draft in
            CollectSheet(store: store, draft: draft)
                .preferredColorScheme(store.preferredSwiftUIColorScheme)
        }
        .sheet(isPresented: $store.showsBearImport) {
            BearImportView(store: store)
                .preferredColorScheme(store.preferredSwiftUIColorScheme)
        }
        .sheet(isPresented: $store.showsKeyboardHelp) {
            KeyboardHelp()
        }
        .sheet(isPresented: $store.showsTagBrowser) {
            TagBrowser(store: store)
                .preferredColorScheme(store.preferredSwiftUIColorScheme)
        }
        .sheet(isPresented: $store.isQuickOpenPresented, onDismiss: {
            if store.chooseFolderAfterQuickOpen {
                store.chooseFolderAfterQuickOpen = false
                store.presentAddLibraryPanel()
            }
        }) {
            QuickOpenSheet(
                catalog: { store.quickOpenCatalog }, colors: store.activeColors,
                libraryLabel: store.libraryLabel, displayLocation: store.displayLocation,
                isCloudLibrary: { store.latestSnapshotsByLibrary[$0]?.isICloudDrive == true },
                cancel: { store.isQuickOpenPresented = false },
                chooseFolder: {
                    store.chooseFolderAfterQuickOpen = true
                    store.isQuickOpenPresented = false
                },
                searchText: { store.replaceSearchQuery($0, scope: $1) },
                reveal: store.revealInFinder, open: store.openQuickOpenResult
            )
            .preferredColorScheme(store.preferredSwiftUIColorScheme)
        }
        .sheet(item: $store.linkSheet) { choice in
            LinkChoiceView(store: store, choice: choice)
                .preferredColorScheme(store.preferredSwiftUIColorScheme)
        }
        .sheet(item: $store.activeSTLPreview) { request in
            STLPreviewSheetView(
                request: request,
                libraryLookup: { store.library(for: $0) },
                isContextValid: {
                    store.activeSTLPreview == request &&
                        (request.sourceDocumentID == nil || store.currentDocumentID == request.sourceDocumentID)
                },
                themeSnapshot: store.activeThemeSnapshot,
                onClose: { store.activeSTLPreview = nil }
            )
            .preferredColorScheme(store.preferredSwiftUIColorScheme)
            .onChange(of: store.currentDocumentID) { _, currentID in
                if let source = request.sourceDocumentID, source != currentID {
                    store.activeSTLPreview = nil
                }
            }
        }
        .sheet(item: $store.exclusionsEditorLibrary) { library in
            LibraryExclusionsEditorView(store: store, library: library) {
                store.exclusionsEditorLibrary = nil
            }
            .preferredColorScheme(store.preferredSwiftUIColorScheme)
        }
        .sheet(item: $store.sharingEditorLibrary) { library in
            LibrarySharingSettingsView(store: store, library: library) {
                store.sharingEditorLibrary = nil
            }
            .preferredColorScheme(store.preferredSwiftUIColorScheme)
        }
        .modifier(ComparisonSheets(store: store))
        .frame(minWidth: 920, minHeight: 600)
    }

    private func presentSettings(tab: NeonInkSettingsTab) {
        coordinator.selectedSettingsTab = tab
        NSApp.activate(ignoringOtherApps: true)
        openSettings()
    }
}
