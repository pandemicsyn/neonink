import AppKit
import Sparkle
import SwiftUI
import NeonInkCore

@MainActor
final class NeonInkAppDelegate: NSObject, NSApplicationDelegate, SPUUpdaterDelegate {
    private var updates: SPUStandardUpdaterController?

    func allowedChannels(for updater: SPUUpdater) -> Set<String> { ["beta"] }

    func checkForUpdates() {
        updates?.checkForUpdates(nil)
    }

    private var appearanceObservation: NSKeyValueObservation?
    var onSystemAppearanceChange: ((ThemeAppearance) -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil {
            updates = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
        }
        NSApp.setActivationPolicy(.regular)
        AppIcon.current.apply()
        NSApp.activate(ignoringOtherApps: true)
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] app, _ in
            let match = app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
            let detected: ThemeAppearance = (match == .darkAqua) ? .dark : .light
            DispatchQueue.main.async {
                self?.onSystemAppearanceChange?(detected)
            }
        }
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

                Divider()

                Button("Refresh Libraries") {
                    store.refreshAllLibraries()
                }
                .keyboardShortcut("r", modifiers: .command)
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

                Button(store.showOutline ? "Hide Outline" : "Show Outline") {
                    store.showOutline.toggle()
                }
                .keyboardShortcut("o", modifiers: [.command, .option])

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
                    DocumentListView(store: store)
                        .navigationSplitViewColumnWidth(min: 230, ideal: 280, max: 380)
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
        .frame(minWidth: 920, minHeight: 600)
    }
}
