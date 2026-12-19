import AppKit
import NeonInkCore
import Sparkle
import SwiftUI

@MainActor
final class NeonInkAppDelegate: NSObject, NSApplicationDelegate, SPUUpdaterDelegate {
    private var updates: SPUStandardUpdaterController?

    func allowedChannels(for updater: SPUUpdater) -> Set<String> { ["beta"] }

    func checkForUpdates() {
        updates?.checkForUpdates(nil)
    }

    private var appearanceObservation: NSKeyValueObservation?
    var onSystemAppearanceChange: ((ThemeAppearance) -> Void)?
    var onShouldTerminate: (() -> NSApplication.TerminateReply)?
    var onWillTerminate: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil {
            updates = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
        }
        NSApp.setActivationPolicy(.regular)
        AppIcon.current.apply()
        NSApp.activate(ignoringOtherApps: true)
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] app, _ in
            DispatchQueue.main.async {
                let match = app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
                let detected: ThemeAppearance = (match == .darkAqua) ? .dark : .light
                self?.onSystemAppearanceChange?(detected)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        onShouldTerminate?() ?? .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct NeonInkApp: App {
    @NSApplicationDelegateAdaptor(NeonInkAppDelegate.self) private var appDelegate
    @State private var store: AppStore

    init() {
        let args = ProcessInfo.processInfo.arguments
        let persistence: PersistenceStore
        if let idx = args.firstIndex(of: "--state-path"), args.indices.contains(idx + 1) {
            persistence = PersistenceStore(fileURL: URL(fileURLWithPath: args[idx + 1]))
        } else {
            persistence = PersistenceStore()
        }
        let createdStore = AppStore(persistence: persistence, autoLaunchRestore: true)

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

        _store = State(initialValue: createdStore)
    }

    var body: some Scene {
        WindowGroup("Neon Ink") {
            MainContentView(store: store)
                .preferredColorScheme(store.preferredSwiftUIColorScheme)
                .onAppear {
                    appDelegate.onSystemAppearanceChange = { detected in
                        store.updateSystemColorScheme(detected)
                    }
                    appDelegate.onShouldTerminate = {
                        guard store.hasPendingLibraryRemovalCleanup else {
                            return .terminateNow
                        }
                        Task { @MainActor in
                            await withTaskGroup(of: Void.self) { group in
                                group.addTask {
                                    await store.flushPendingLibraryRemovalCleanup()
                                }
                                group.addTask {
                                    try? await Task.sleep(for: .seconds(2))
                                }
                                _ = await group.next()
                                group.cancelAll()
                            }
                            NSApp.reply(toApplicationShouldTerminate: true)
                        }
                        return .terminateLater
                    }
                    appDelegate.onWillTerminate = {
                        store.saveImmediately()
                        store.shutdownMonitoring()
                    }
                    store.updateSystemColorScheme(AppStore.detectSystemAppearance())
                }
        }
        .defaultSize(width: 1240, height: 800)
        .commands {
            CommandGroup(after: .appInfo) {
                if Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil {
                    Button("Check for Updates…") { appDelegate.checkForUpdates() }
                }
            }

            CommandGroup(replacing: .newItem) {
                Button("Add Library…") {
                    store.presentAddLibraryPanel()
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])

                Button("Quick Open…") {
                    store.isQuickOpenPresented = true
                }
                .keyboardShortcut("k", modifiers: .command)

                Button("Search Libraries…") {
                    store.selectSearch()
                }
                .keyboardShortcut("f", modifiers: [.command, .option])

                Divider()

                Button("Refresh Libraries") {
                    store.refreshAllLibraries()
                }
                .keyboardShortcut("r", modifiers: .command)

                Button("Rebuild Search Index") {
                    store.rebuildSearchIndex()
                }
                .disabled(store.libraries.isEmpty || store.isRebuildingSearchIndex)
            }

            CommandGroup(replacing: .appSettings) {
                Button("Appearance & Themes…") {
                    store.isSettingsPresented = true
                }
                .keyboardShortcut(",", modifiers: .command)
            }

            CommandGroup(after: .textEditing) {
                Divider()
                Button("Find in Document…") {
                    store.openFind()
                }
                .keyboardShortcut("f", modifiers: .command)

                Button("Find Next") {
                    store.nextFindMatch()
                }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(store.findMatches.isEmpty)

                Button("Find Previous") {
                    store.previousFindMatch()
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(store.findMatches.isEmpty)
            }

            CommandMenu("Navigate") {
                Button("Back") {
                    store.goBack()
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!store.canGoBack)

                Button("Forward") {
                    store.goForward()
                }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!store.canGoForward)

                Divider()

                Button("Previous Document") {
                    store.selectAdjacentDocument(offset: -1)
                }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])

                Button("Next Document") {
                    store.selectAdjacentDocument(offset: 1)
                }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])

                Divider()

                Button("Review Inbox") {
                    store.selectReviewInbox()
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])

                Button("Compare Changes Since Last Read") {
                    store.isDocumentChangesPresented = true
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(!store.canCompareCurrentDocumentChanges)

                Divider()

                Button(store.showOutline ? "Hide Inspector" : "Show Inspector") {
                    store.showOutline.toggle()
                }
                .keyboardShortcut("o", modifiers: [.command, .option])

                Button("Show Backlinks") {
                    store.showOutline = true
                    store.selectedInspectorTab = .backlinks
                    store.refreshBacklinksForCurrentDocument()
                }
                .keyboardShortcut("b", modifiers: [.command, .option])
                .disabled(store.currentDocumentID == nil)

                Button(store.showSourceView ? "Show Rendered Reader" : "Show Source View") {
                    store.toggleSourceView()
                }
                .keyboardShortcut("u", modifiers: [.command, .option])
                .disabled(!store.canToggleSourceView)

                Button(store.isDistractionFree ? "Exit Distraction-Free Mode" : "Distraction-Free Mode") {
                    store.isDistractionFree.toggle()
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
            }
        }
    }
}

struct MainContentView: View {
    @Bindable var store: AppStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let colors = store.activeColors

        Group {
            if store.isDistractionFree {
                ReaderContainerView(store: store)
            } else {
                NavigationSplitView {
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
                                store.middlePane = .documents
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
                            }
                        )
                        .navigationSplitViewColumnWidth(min: 260, ideal: 310, max: 420)

                    case .documents:
                        DocumentListView(store: store)
                            .navigationSplitViewColumnWidth(min: 230, ideal: 280, max: 380)
                    }
                } detail: {
                    ReaderContainerView(store: store)
                }
                .navigationSplitViewStyle(.balanced)
            }
        }
        .background(colors.windowBackground.swiftUIColor)
        .onChange(of: colorScheme) { _, newValue in
            if store.appearance.mode == .system && store.livePreviewOverride == nil {
                store.updateSystemColorScheme(newValue == .dark ? .dark : .light)
            }
        }
        .sheet(isPresented: $store.isQuickOpenPresented) {
            QuickOpenSheet(store: store)
        }
        .sheet(isPresented: $store.isSettingsPresented) {
            AppearanceSettingsView(store: store)
                .onDisappear {
                    store.endLivePreview()
                }
        }
        .sheet(item: $store.exclusionsEditorLibrary) { library in
            LibraryExclusionsEditorView(
                libraryID: library.id,
                libraryName: library.displayName,
                libraryRootPath: library.rootPath,
                initialExclusions: library.exclusions,
                suggestedFolderPaths: store.suggestedExclusionFolders(for: library.id),
                colors: store.activeColors,
                onSave: { libraryID, updatedExclusions in
                    store.updateLibraryExclusions(id: libraryID, exclusions: updatedExclusions)
                },
                onCancel: {
                    store.exclusionsEditorLibrary = nil
                }
            )
        }
        .sheet(
            item: $store.sharingEditorLibrary,
            onDismiss: {
                store.handleSharingEditorDidDismiss()
            }
        ) { library in
            let liveLibrary = store.library(for: library.id) ?? library
            LibrarySharingSettingsView(
                library: liveLibrary,
                grantStatus: store.mcpGrantStatus(for: liveLibrary.id),
                isOffline: store.offlineLibraryIDs.contains(liveLibrary.id),
                storeError: store.mcpAccessStoreError,
                storeErrorMessage: store.mcpAccessStoreErrorMessage,
                colors: store.activeColors,
                onSave: { libraryID, level in
                    if store.setMCPAccessLevel(level, for: libraryID) {
                        store.sharingEditorLibrary = nil
                    }
                },
                onOpenExclusions: { libraryID in
                    store.transitionFromSharingToExclusions(for: libraryID)
                },
                onResetAllGrants: {
                    _ = store.resetAllMCPAccessGrants()
                },
                onCancel: {
                    store.sharingEditorLibrary = nil
                }
            )
        }
        .sheet(isPresented: $store.isDocumentChangesPresented) {
            if let comparison = store.currentDocumentComparison,
               let priorText = comparison.priorText {
                DocumentChangesView(
                    title: comparison.title,
                    relativePath: comparison.relativePath,
                    format: comparison.format,
                    priorText: priorText,
                    currentText: comparison.currentText,
                    priorLabel: "Last Read (\(comparison.priorRevisionShortLabel))",
                    currentLabel: "Current (\(comparison.currentRevisionShortLabel))",
                    themeSnapshot: store.activeThemeSnapshot,
                    onJumpToCurrentLine: { line, utf16Offset in
                        store.jumpFromChangesView(lineNumber: line, utf16Offset: utf16Offset)
                    },
                    onClose: {
                        store.isDocumentChangesPresented = false
                    }
                )
                .frame(minWidth: 760, idealWidth: 920, minHeight: 540, idealHeight: 680)
            }
        }
        .frame(minWidth: 920, minHeight: 600)
    }
}
