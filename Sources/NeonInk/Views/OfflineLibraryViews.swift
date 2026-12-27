import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI

/// The same two actions wherever Neon Ink explains an offline library.
struct OfflineLibraryActions: View {
    let libraries: OfflineLibraries
    var isRefreshing = false
    var controlSize = ControlSize.regular
    let refresh: ([UUID]) -> Void
    let reconnect: (UUID) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { buttons }
            VStack(alignment: .leading, spacing: 6) { buttons }
        }
        .controlSize(controlSize)
    }

    @ViewBuilder private var buttons: some View {
        // Keep the button enabled while it works so keyboard focus stays here.
        KeyboardActionButton(
            title: "Refresh", label: libraries.single.map { "Refresh \($0.name)" } ?? "Refresh offline libraries",
            help: "Look for the folder in the same place." + (libraries.accessWarning == nil ? "" : " Agent access stays the same."),
            isWorking: isRefreshing
        ) { refresh(libraries.items.map(\.id)) }
            .fixedSize()
            .overlay {
                if isRefreshing {
                    ProgressView().controlSize(.mini).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        if let library = libraries.single {
            KeyboardActionButton(
                title: "Reconnect Folder…", label: "Reconnect \(library.name)",
                help: libraries.accessWarning ?? "Choose the folder in its current location."
            ) { reconnect(library.id) }
                .fixedSize()
        } else {
            OfflineActionMenu(
                title: "Reconnect Folder…", help: libraries.accessWarning ?? "Choose a library to reconnect.",
                libraries: libraries.items, choose: reconnect
            )
            .fixedSize()
        }
    }
}

/// Tab skips SwiftUI buttons unless Keyboard Navigation is on in System Settings, and these may be the only
/// way to go on. AppKit controls can join the Tab order either way and stay a single stop.
struct KeyboardActionButton: NSViewRepresentable {
    enum Key: String {
        case none = "", escape = "\u{1b}", `return` = "\r"
    }

    let title: String
    /// Read by VoiceOver instead of the title.
    var label: String?
    var help: String?
    var isWorking = false
    /// Works anywhere in the window. SwiftUI’s keyboardShortcut doesn’t reach AppKit controls.
    var key = Key.none
    /// Starts with keyboard focus, for a button that replaces the one just pressed.
    var takesFocus = false
    let action: () -> Void

    func makeNSView(context: Context) -> KeyboardButton {
        let button = KeyboardButton(title: title, target: nil, action: #selector(KeyboardButton.press))
        button.target = button
        button.bezelStyle = .push
        button.takesFocus = takesFocus
        return button
    }

    func updateNSView(_ button: KeyboardButton, context: Context) {
        button.onPress = action
        button.match(context.environment, help: help)
        // The clear title keeps the button’s width under the spinner.
        button.title = title
        button.keyEquivalent = key.rawValue
        if isWorking {
            button.attributedTitle = NSAttributedString(string: title, attributes: [
                .foregroundColor: NSColor.clear, .font: button.font ?? .systemFont(ofSize: NSFont.systemFontSize)
            ])
        }
        // The label names the library. Clear the title so VoiceOver doesn’t read both.
        if let label {
            button.cell?.setAccessibilityLabel(label)
            button.cell?.setAccessibilityTitle("")
        }
        button.cell?.setAccessibilityValue(isWorking ? "Checking" : nil)
    }
}

private struct OfflineActionMenu: NSViewRepresentable {
    let title: String
    let help: String
    let libraries: [OfflineLibraries.Item]
    let choose: (UUID) -> Void

    func makeNSView(context: Context) -> KeyboardMenuButton {
        let button = KeyboardMenuButton(frame: .zero, pullsDown: true)
        button.bezelStyle = .push
        return button
    }

    func updateNSView(_ button: KeyboardMenuButton, context: Context) {
        button.onChoose = choose
        button.match(context.environment, help: help)
        button.show(title, choices: libraries.map { .init(id: $0.id, name: $0.name) })
    }
}

extension NSWindow {
    func moveKeyFocus(back: Bool) {
        if back { selectPreviousKeyView(nil) } else { selectNextKeyView(nil) }
    }
}

private extension NSButton {
    func match(_ environment: EnvironmentValues, help: String?) {
        controlSize = environment.controlSize == .small ? .small : .regular
        font = .systemFont(ofSize: NSFont.systemFontSize(for: controlSize))
        isEnabled = environment.isEnabled
        toolTip = help
        // VoiceOver sees a button’s cell, not its view.
        cell?.setAccessibilityHelp(help)
    }

    var canTakeKeyboardFocus: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }

    /// Space presses the focused control once, however long someone holds it.
    /// Tab moves on from here because SwiftUI’s hosting view doesn’t pass it to the window.
    func handleFocusKey(_ event: NSEvent) -> Bool {
        if event.keyCode == 48, event.modifierFlags.isDisjoint(with: [.command, .control, .option]), let window {
            window.moveKeyFocus(back: event.modifierFlags.contains(.shift))
            return true
        }
        guard event.charactersIgnoringModifiers == " ",
              event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]) else { return false }
        if !event.isARepeat { performClick(nil) }
        return true
    }
}

final class KeyboardButton: NSButton {
    var onPress: (() -> Void)?
    var takesFocus = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard takesFocus, window != nil else { return }
        takesFocus = false
        // Wait for SwiftUI to finish this update.
        Task { window?.makeFirstResponder(self) }
    }

    override var canBecomeKeyView: Bool { canTakeKeyboardFocus }

    override func keyDown(with event: NSEvent) {
        if !handleFocusKey(event) { super.keyDown(with: event) }
    }

    @objc func press() { onPress?() }
}

class KeyboardMenuButton: NSPopUpButton {
    struct Choice: Equatable {
        let id: UUID
        let name: String
    }

    var onChoose: ((UUID) -> Void)?
    private var choices: [Choice] = []

    override var canBecomeKeyView: Bool { canTakeKeyboardFocus }

    override func keyDown(with event: NSEvent) {
        if !handleFocusKey(event) { super.keyDown(with: event) }
    }

    /// Rebuilds only when the libraries change, so an update can’t disturb an open menu.
    func show(_ title: String, choices: [Choice]) {
        guard let menu else { return }
        if self.choices == choices, let first = menu.items.first {
            if first.title != title { first.title = title }
            return
        }
        self.choices = choices
        menu.removeAllItems()
        // A pull-down shows its first item as the button’s title.
        menu.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
        for choice in choices {
            let item = NSMenuItem(title: choice.name, action: #selector(choose), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.id
            menu.addItem(item)
        }
    }

    @objc private func choose(_ item: NSMenuItem) {
        if let id = item.representedObject as? UUID { onChoose?(id) }
    }
}

extension OfflineLibraryActions {
    init(store: AppStore, libraries: OfflineLibraries) {
        self.init(
            libraries: libraries, isRefreshing: libraries.items.contains { store.scanningLibraryIDs.contains($0.id) },
            refresh: { store.refreshOfflineLibraries($0) }, reconnect: { store.presentReconnectPanel(for: $0) }
        )
    }
}

/// Fills the middle pane when it has nothing to list until a folder comes back.
struct OfflineLibraryEmptyState: View {
    let store: AppStore
    let libraries: OfflineLibraries
    let message: String

    var body: some View {
        M2EmptyStateView(
            systemImage: "folder.badge.questionmark", title: libraries.title,
            message: message + " " + libraries.guidance, colors: store.activeColors
        ) {
            OfflineLibraryActions(store: store, libraries: libraries)
        }
        .help(libraries.single.flatMap { store.library(for: $0.id)?.rootPath } ?? "")
    }
}

/// Sits above the requests Neon Ink can still reach.
struct OfflineInboxNotice: View {
    let libraries: OfflineLibraries
    let colors: ThemePaletteColors
    let actions: OfflineLibraryActions?

    var body: some View {
        let notice = libraries.exclusion(of: "requests")
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                // A long folder name must not push the buttons or the list away.
                Text(verbatim: notice)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(3).truncationMode(.middle)
                    .help(notice)
                    .accessibilityLabel("Offline library notice: \(notice)")
                if let actions {
                    Text(verbatim: libraries.guidance)
                        .font(.system(size: 11))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                    actions
                }
            }
            .foregroundStyle(colors.text.swiftUIColor)
            // Keep the text from becoming a tall strip while the split view measures a zero width.
            .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
        .accessibilityElement(children: .contain)
    }
}

/// Holds the selected note’s place in the reader while there is nothing to read.
struct UnloadedNoteView: View {
    let store: AppStore
    let id: DocumentID
    @State private var showsProgress = false

    var body: some View {
        let colors = store.activeColors
        VStack(spacing: 10) {
            switch store.unloadedNote(id) {
            case .offline(let library, let listOffersRecovery):
                icon("doc.text", colors: colors)
                title(id.fileName, colors: colors)
                Text("“\(library.name)” is offline. Reconnect it to open this note.")
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                if !listOffersRecovery, let libraries = OfflineLibraries([library]) {
                    Text(libraries.guidance).foregroundStyle(colors.mutedText.swiftUIColor)
                    OfflineLibraryActions(store: store, libraries: libraries)
                }
                chooseAnother
            case .checking:
                ZStack {
                    if showsProgress { ProgressView("Looking for “\(id.fileName)”…") }
                }
                // Most checks finish before anyone needs to hear about them.
                .task {
                    try? await Task.sleep(for: .milliseconds(400))
                    if !Task.isCancelled { showsProgress = true }
                }
                .onDisappear { showsProgress = false }
            case .missing:
                icon("doc.questionmark", colors: colors)
                title("Can’t open “\(id.fileName)”", colors: colors)
                Text("The file may have been moved, deleted, or become unreadable.")
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                chooseAnother
            }
        }
        .font(.system(size: 12))
        .multilineTextAlignment(.center)
        .frame(maxWidth: 360)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func icon(_ name: String, colors: ThemePaletteColors) -> some View {
        Image(systemName: name)
            .font(.system(size: 30, weight: .light))
            .foregroundStyle(colors.mutedText.swiftUIColor)
            .accessibilityHidden(true)
    }

    private func title(_ text: String, colors: ThemePaletteColors) -> some View {
        Text(verbatim: text)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(colors.text.swiftUIColor)
            .lineLimit(3).truncationMode(.middle)
            .help(id.relativePath)
            .accessibilityAddTraits(.isHeader)
    }

    /// Quick Open leaves the current collection or library selected until someone opens a note.
    @ViewBuilder private var chooseAnother: some View {
        if store.libraries.contains(where: { !store.offlineLibraryIDs.contains($0.id) }) {
            Button("Choose Another Note…") { store.quickOpen() }
                .buttonStyle(.link)
                .help("Quick Open (⌘K)")
                .accessibilityHint("Opens Quick Open")
        }
    }
}
