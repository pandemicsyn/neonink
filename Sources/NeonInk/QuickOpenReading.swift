import AppKit
import NeonInkCore
import SwiftUI

/// Temporary choices for one note. The regular appearance, sidebars and mode
/// stay where they are, so ending the session reveals them again.
struct QuickOpenReadingSession: Identifiable {
    let id = UUID()
    let name: String
    var documentID: DocumentID
    let sidebarVisible: Bool
    /// A newer choice in Settings or Quick Open clears the part it replaces.
    var themeID: String?
    var typeface: ReadingTypeface?
    var fontSize: Double?
    let usualMode: MarkdownWorkspaceMode
    let usuallyShowsSource: Bool

    init(name: String, documentID: DocumentID, setup: SavedReadingSetup,
         usualMode: MarkdownWorkspaceMode = .read, usuallyShowsSource: Bool = false) {
        self.name = name
        self.documentID = documentID
        sidebarVisible = setup.sidebarVisible
        themeID = setup.themeID
        typeface = setup.typeface
        let range = ReadingTypographySettings.fontSizeRange
        fontSize = min(max(setup.fontSize, range.lowerBound), range.upperBound)
        self.usualMode = usualMode
        self.usuallyShowsSource = usuallyShowsSource
    }

    /// Resolved each time, so edits to a custom theme show and a deleted one falls back.
    func theme(customThemes: [ThemeDefinition]) -> ThemeDefinition? {
        guard let themeID else { return nil }
        return SavedReadingSetup(themeID: themeID).resolvedTheme(customThemes: customThemes)
    }

    func typography(over usual: ReadingTypographySettings) -> ReadingTypographySettings {
        var result = usual
        if let typeface { result.typeface = typeface }
        if let fontSize { result.fontSize = fontSize }
        return result
    }
}

/// The usual sidebars keep their own state while a reading session borrows the window.
struct ReadingColumns {
    private(set) var usual = WorkspaceColumns()
    private(set) var reading: WorkspaceColumns?

    var visibility: NavigationSplitViewVisibility {
        get { reading?.visibility ?? usual.visibility }
        set {
            if reading == nil { usual.visibility = newValue } else { reading?.visibility = newValue }
        }
    }

    /// Space for the inspector, Research and a new folder applies to both.
    mutating func update(_ change: (inout WorkspaceColumns) -> Void) {
        change(&usual)
        if var next = reading {
            change(&next)
            reading = next
        }
    }

    /// Pass nil to end the session.
    mutating func read(sidebar: Bool?) {
        guard let sidebar else { reading = nil; return }
        var next = usual
        // In the three-column Mac split, doubleColumn hides Libraries and
        // keeps the note list. detailOnly can reopen a collapsed sidebar.
        if sidebar { next.showSidebar() } else { next.hideSidebar() }
        reading = next
    }
}

extension AppStore {
    /// Reading setups need an open Markdown note that nothing covers. An
    /// unresolved conflict or an editor that's still opening has to finish first.
    var canStartReadingSetup: Bool {
        guard let document = loadedDocument, document.id == currentDocumentID,
              document.format == .markdown, document.canRenderRichMarkdown else { return false }
        return !hasPendingReaderOpen && openingMode == nil && !sourceEditor.isOpening
            && sourceEditor.paneState?.canReturnToReader != false && sourceEditor.paneState?.conflict == nil
            && !isPresentingWhatsNew && noteDrafts.active == nil && creation == nil
            && !researchCoversReader && !isDistractionFree
    }

    /// Call this after dismissing Quick Open, in the same event or from the
    /// sheet's `onDismiss`. The work outlives the sheet. The result says whether
    /// the setup is showing and is safe to ignore.
    @discardableResult
    func startReadingSetup(_ command: SavedCommand) -> Task<Bool, Never> {
        Task { await openReadingSetup(command) }
    }

    private func openReadingSetup(_ command: SavedCommand) async -> Bool {
        guard command.input == .reading, canStartReadingSetup else { return false }
        // Naming a new note can change its ID, so settle that before holding on to one.
        if newNoteTitle != nil || sourceEditor.session.pendingFileMove != nil {
            await finishNewNoteTitle()
            // Opening another note waits for the same title and stays pending past this check.
            guard canStartReadingSetup else { return false }
        }
        guard let id = currentDocumentID else { return false }
        let mode = sourceEditor.mode
        let showedSource = showSourceView
        // Saves or keeps a recovery copy first. If that fails, the editor stays
        // open with its text and nothing about the view changes.
        guard await sourceEditor.openReader(), canStartReadingSetup, currentDocumentID == id else { return false }
        // Another setup may already be showing. Its record of the usual view still applies.
        let previous = themes.readingSession
        themes.readingSession = QuickOpenReadingSession(
            name: command.name, documentID: id, setup: command.reading,
            usualMode: previous?.usualMode ?? mode, usuallyShowsSource: previous?.usuallyShowsSource ?? showedSource
        )
        if showSourceView { setShowSourceView(false) }
        themes.reRenderPreservingAnchor()
        AccessibilityNotification.Announcement("\(command.name). Press Escape to end reading.").post()
        return true
    }

    /// Choosing Live or Source ends a session too. Pass false there to keep that newer choice.
    func endReadingSetup(restoringMode: Bool = true) {
        guard let session = themes.readingSession else { return }
        themes.readingSession = nil
        themes.reRenderPreservingAnchor()
        AccessibilityNotification.Announcement("Your usual view is back.").post()
        guard restoringMode, currentDocumentID == session.documentID, !sourceEditor.isEditing else { return }
        if session.usualMode != .read {
            sourceEditor.selectMode(session.usualMode)
        } else if session.usuallyShowsSource {
            setShowSourceView(true)
        }
    }

    /// The next note opens in the usual view. A rename updates the session first.
    func readingDocumentDidChange() {
        guard let session = themes.readingSession, session.documentID != currentDocumentID else { return }
        themes.readingSession = nil
    }
}

struct QuickOpenReadingFooter: View {
    let store: AppStore

    var body: some View {
        if let session = store.themes.readingSession {
            let snapshot = store.activeThemeSnapshot
            let colors = snapshot.colors
            let details = "\(snapshot.theme.name) · \(Int(snapshot.typography.fontSize.rounded())) pt"
            VStack(spacing: 0) {
                Rectangle().fill(colors.border.swiftUIColor).frame(height: 1)
                HStack(spacing: 10) {
                    Image(systemName: "book").foregroundStyle(colors.accent.swiftUIColor).accessibilityHidden(true)
                    ViewThatFits(in: .horizontal) {
                        Text("\(session.name) · Only this window · \(details)").fixedSize()
                        Text("\(session.name) · \(details)").fixedSize()
                        Text(session.name).truncationMode(.middle)
                    }
                    .lineLimit(1).font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
                    .accessibilityLabel("\(session.name), \(details)")
                    Spacer(minLength: 8)
                    Button { store.endReadingSetup() } label: {
                        HStack(spacing: 6) {
                            Text("End Reading").fontWeight(.semibold)
                            Text("Esc").font(.caption).opacity(0.8).accessibilityHidden(true)
                        }
                        .foregroundStyle(colors.windowBackground.swiftUIColor)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(colors.accent.swiftUIColor, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain).fixedSize()
                    .help("Go back to your usual view (Esc)")
                    .accessibilityLabel("End Reading")
                    .accessibilityHint("Brings back your usual theme, type and sidebars")
                    .accessibilityIdentifier("reader.reading.end")
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
            }
            .background(colors.windowBackground.swiftUIColor)
            .background(ReadingWindow(store: store).frame(width: 0, height: 0))
            .onChange(of: store.sourceEditor.isEditing) { _, editing in
                if editing { store.endReadingSetup(restoringMode: false) }
            }
        }
    }
}

/// Watches the reader's window for Escape and for closing. A keyboard shortcut
/// on the button would take Escape before a text field or search could use it.
struct ReadingWindow: NSViewRepresentable {
    let store: AppStore

    enum Escape { case pass, closeFind, end }

    @MainActor
    static func escape(in store: AppStore, window: NSWindow) -> Escape {
        guard store.themes.readingSession != nil, window.attachedSheet == nil,
              store.noteDrafts.active == nil, !store.isPresentingWhatsNew, store.creation == nil,
              store.passageResearch == nil, !store.showsAskInspector, !store.sourceEditor.isEditing else { return .pass }
        let responder = window.firstResponder
        if let text = responder as? NSText, text.isEditable { return .pass }
        // Search results and the review inspector have their own use for Escape.
        if !(responder is NSText), let view = responder as? NSView, view !== window.contentView, !view.isHiddenOrHasHiddenAncestor {
            let reviewing = store.showOutline && store.selectedInspectorTab == .review
            if store.middlePane == .search || reviewing { return .pass }
        }
        return store.find.isPresented ? .closeFind : .end
    }

    final class Probe: NSView {
        weak var store: AppStore?
        private var monitor: Any?
        private var closing: (any NSObjectProtocol)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window, window.isKeyWindow else { return event }
                return handle(event, in: window) ? nil : event
            }
            closing = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.store?.endReadingSetup() }
            }
        }

        func handle(_ event: NSEvent, in window: NSWindow) -> Bool {
            guard event.type == .keyDown, event.keyCode == 53, !event.isARepeat, // Escape
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty, let store else { return false }
            switch ReadingWindow.escape(in: store, window: window) {
            case .pass: return false
            case .closeFind: store.find.close()
            case .end: store.endReadingSetup()
            }
            return true
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let closing { NotificationCenter.default.removeObserver(closing) }
            monitor = nil
            closing = nil
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.store = store
        return probe
    }

    func updateNSView(_ probe: Probe, context: Context) { probe.store = store }

    static func dismantleNSView(_ probe: Probe, coordinator: ()) { probe.stop() }
}
