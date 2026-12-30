import AppKit
import NeonInkCore
import NeonInkKit
import SwiftUI
import UniformTypeIdentifiers

struct LibraryTarget: Equatable {
    let id: DocumentID
    let folder: Bool
    var directory: String { folder ? id.relativePath : id.directoryPath }
    var root: Bool { id.relativePath.isEmpty }
}

extension FocusedValues {
    @Entry var favoriteTarget: DocumentID?
    @Entry var libraryTarget: LibraryTarget?
}

@MainActor
enum LibraryTransfer {
    static let type = UTType(exportedAs: "app.neonink.library-item", conformingTo: .data)
    @Observable final class Clipboard {
        var copied: (Data, DocumentID)?
    }

    static let clipboard = Clipboard()
    static var copied: (Data, DocumentID)? { clipboard.copied }
    static var dragged: (Data, DocumentID)?

    static func copy(_ id: DocumentID) {
        let data = Data(UUID().uuidString.utf8)
        clipboard.copied = (data, id)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: .init(type.identifier))
    }

    static func copyProvider(_ id: DocumentID) -> NSItemProvider {
        let token = Data(UUID().uuidString.utf8)
        clipboard.copied = (token, id)
        return provider(for: token)
    }

    static func drag(_ id: DocumentID) -> NSItemProvider {
        let data = Data(UUID().uuidString.utf8)
        dragged = (data, id)
        return provider(for: data)
    }

    private static func provider(for data: Data) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(for: type, visibility: .ownProcess) { completion in
            completion(data, nil)
            return nil
        }
        return provider
    }

    static func paste(store: AppStore, target: LibraryTarget) {
        guard let (token, id) = copied, id.libraryID == target.id.libraryID,
              NSPasteboard.general.data(forType: .init(type.identifier)) == token else {
            NSSound.beep()
            return
        }
        store.organize(id, action: .copy, directory: target.directory)
    }
}

struct LibraryItemActions: View {
    let store: AppStore
    let target: LibraryTarget
    var requiresFocus = false
    /// Turn these off in a menu that stays in the window. Its key equivalents could act on
    /// the row under the pointer, while the Library menu’s follow keyboard focus.
    var showsShortcuts = true

    /// A menu assembled before navigation may still receive its key equivalent.
    private var available: Bool {
        store.canUseWorkspaceCommands &&
            (!requiresFocus || (store.focusedLibraryItem == target && !(store.itemReaderWindow?.firstResponder is NSText)))
    }

    var body: some View {
        if !target.root {
            Button("Copy", systemImage: "doc.on.doc") {
                guard available else { return }
                LibraryTransfer.copy(target.id)
            }
        }
        Button("Paste", systemImage: "doc.on.clipboard") {
            guard available else { return }
            LibraryTransfer.paste(store: store, target: target)
        }.disabled(LibraryTransfer.copied?.1.libraryID != target.id.libraryID)
        if !target.root {
            Divider()
            Button("Rename…", systemImage: "pencil") {
                guard available else { return }
                store.organize(target.id, action: .move, directory: target.id.directoryPath, rename: true)
            }.keyboardShortcut(showsShortcuts ? KeyboardShortcut("e", modifiers: [.command, .shift]) : nil)
            Button("Move To…", systemImage: "folder") {
                guard available else { return }
                store.chooseFolder(target.id)
            }.keyboardShortcut(showsShortcuts ? KeyboardShortcut("j", modifiers: [.command, .shift]) : nil)
            Divider()
            Button("Move to Trash…", systemImage: "trash", role: .destructive) {
                guard available else { return }
                store.organize(target.id, action: .trash)
            }.keyboardShortcut(showsShortcuts ? KeyboardShortcut(.delete, modifiers: .command) : nil)
        }
    }
}

/// Library menu commands for the row with keyboard focus.
struct FocusedLibraryCommands: View {
    let store: AppStore
    let itemTarget: LibraryTarget?

    var body: some View {
        // Read the store directly. A scene value can stay empty after a
        // sheet or alert closes, although the row still has focus.
        if let id = store.focusedCollection {
            CollectionCommands(store: store, id: id)
            Divider()
        } else if let itemTarget, store.noteDrafts.active == nil {
            LibraryItemActions(store: store, target: itemTarget, requiresFocus: true)
            Divider()
        }
    }
}

extension View {
    @ViewBuilder
    func libraryItem(_ store: AppStore, id: DocumentID, folder: Bool = false, focused: Bool) -> some View {
        let target = LibraryTarget(id: id, folder: folder)
        let row = focusable()
            .focusEffectDisabled()
            .overlay {
                if folder && store.focusedLibraryItem == target && store.itemFeedback.showsFocus {
                    RoundedRectangle(cornerRadius: 7).strokeBorder(store.activeColors.accent.swiftUIColor, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            .background {
                if store.itemFeedback.highlight == target {
                    RoundedRectangle(cornerRadius: 7).fill(store.activeColors.accent.swiftUIColor.opacity(0.22))
                }
            }
            .accessibilityValue(store.itemValue(for: target))
            .onChange(of: focused, initial: true) { _, active in
                store.setItemFocus(target, active: active)
            }
            .onDisappear { store.setItemFocus(target, active: false) }
            .onPasteCommand(of: [LibraryTransfer.type]) { _ in
                guard store.focusedLibraryItem == target else { return }
                LibraryTransfer.paste(store: store, target: target)
            }
            .contextMenu {
                if !folder, store.library(for: id.libraryID)?.isSample != true {
                    let favorite = store.isFavorite(id)
                    Button(favorite ? "Remove from Favorites" : "Add to Favorites", systemImage: favorite ? "star.slash" : "star") {
                        store.toggleFavorite(id)
                    }.disabled(!store.canToggleFavorite(id))
                    Divider()
                }
                if folder, !target.root {
                    CreationActions(store: store, destination: .folder(libraryID: id.libraryID, relativePath: id.relativePath))
                    Divider()
                }
                LibraryItemActions(store: store, target: target)
                if target.root, let library = store.library(for: id.libraryID) {
                    Divider()
                    LibraryActions(store: store, library: library)
                }
            }
        if target.root {
            row.libraryDrop(store, target: target).folderFrame(id)
        } else {
            let source = row.onCopyCommand { store.focusedLibraryItem == target ? [LibraryTransfer.copyProvider(id)] : [] }
            if folder { source.libraryDrop(store, target: target).folderFrame(id) } else { source.onDrag { LibraryTransfer.drag(id) } }
        }
    }

    private func libraryDrop(_ store: AppStore, target: LibraryTarget) -> some View {
        onDrop(of: [LibraryTransfer.type], isTargeted: nil) { providers in
            guard let (token, id) = LibraryTransfer.dragged, id.libraryID == target.id.libraryID,
                  providers.count == 1, let provider = providers.first else { return false }
            provider.loadDataRepresentation(forTypeIdentifier: LibraryTransfer.type.identifier) { data, _ in
                Task { @MainActor in
                    guard data == token, LibraryTransfer.dragged?.0 == token else { return }
                    LibraryTransfer.dragged = nil
                    store.organize(id, action: .move, directory: target.directory)
                }
            }
            return true
        }
    }
}

/// Context menus on a background reader can be invoked while Settings is key.
struct ItemReaderWindow: NSViewRepresentable {
    let store: AppStore

    final class Probe: NSView {
        weak var store: AppStore?
        private var monitor: Any?

        /// Command Delete in a text field must edit text, even in a sheet or
        /// another window. Deliver it before the menu can match it.
        func sendDeleteToText(_ event: NSEvent) -> Bool {
            guard event.type == .keyDown, event.keyCode == 51, // Delete
                  event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
                  let window = event.window, window.firstResponder is NSText else { return false }
            window.sendEvent(event)
            return true
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard let window else { return }
            store?.itemReaderWindow = window
            // AppKit routes Edit commands before SwiftUI's key handlers. Handle
            // only the focused tree/list item and leave all text responders alone.
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
                if event.window === self?.window { self?.store?.itemFeedback.noteInput(event) }
                // A click may activate a SwiftUI button without publishing a FocusState change.
                // Drop the old target before the new button or text control handles the event.
                if event.window === self?.window, event.type == .leftMouseDown || event.keyCode == 48 { // Tab
                    self?.store?.invalidateItemFocus()
                    return event
                }
                if let self, self.sendDeleteToText(event) { return nil }
                // A newly assigned shortcut can be pressed before the menu has
                // rebuilt. Some keyboard layouts also need Shift to type digits.
                if let self, let window = self.window, event.window === window, let store = self.store,
                   let command = store.savedCommands.command(for: event),
                   store.runSavedCommand(command.id, shortcut: command.shortcut, event: event) {
                    return nil
                }
                guard let self, let window = self.window, event.window === window, window.isKeyWindow,
                      window.attachedSheet == nil, !(window.firstResponder is NSText),
                      let store = self.store, store.canUseWorkspaceCommands, let target = store.focusedLibraryItem,
                      !store.organizingItem, store.creation == nil,
                      event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command else { return event }
                switch event.charactersIgnoringModifiers {
                case "z" where store.ownsTrashUndo: store.undoTrash()
                case "c" where !target.root: LibraryTransfer.copy(target.id)
                case "v": LibraryTransfer.paste(store: store, target: target)
                default: return event
                }
                return nil
            }
        }
    }

    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.store = store
        return view
    }

    func updateNSView(_ view: Probe, context: Context) {
        view.store = store
        if let window = view.window { store.itemReaderWindow = window }
    }
}

enum ItemCommand: Equatable, Sendable {
    case copy
    case rename
    case move
    case trash
    case restore

    init(action: LibraryItemPlan.Action, rename: Bool = false) {
        switch action {
        case .copy: self = .copy
        case .move: self = rename ? .rename : .move
        case .trash: self = .trash
        }
    }

    func failureTitle(for name: String) -> String {
        switch self {
        case .copy: "Couldn’t copy “\(name)”"
        case .rename: "Couldn’t rename “\(name)”"
        case .move: "Couldn’t move “\(name)”"
        case .trash: "Couldn’t move “\(name)” to Trash"
        case .restore: "Couldn’t restore “\(name)”"
        }
    }

    func progressTitle(for name: String) -> String {
        switch self {
        case .copy: "Copying “\(name)”…"
        case .rename: "Renaming “\(name)”…"
        case .move: "Moving “\(name)”…"
        case .trash: "Moving “\(name)” to Trash…"
        case .restore: "Restoring “\(name)”…"
        }
    }

    var retryCloudPhrase: String {
        switch self {
        case .copy: "copy it again"
        case .rename: "rename it again"
        case .move: "move it again"
        case .trash: "move it to Trash again"
        case .restore: "try again"
        }
    }

    func unsafeLead(name: String, isFolder: Bool) -> String {
        if isFolder {
            switch self {
            case .copy: "Neon Ink can’t copy everything in “\(name)”. Check its contents in Finder."
            case .move: "Neon Ink can’t move everything in “\(name)”. Check its contents in Finder."
            case .rename: "Neon Ink can’t rename “\(name)”. Check its contents in Finder."
            case .trash: "Neon Ink can’t move “\(name)” to Trash. Check its contents in Finder."
            case .restore: "Neon Ink can’t restore “\(name)”. Check its contents in Finder."
            }
        } else {
            switch self {
            case .copy: "Neon Ink can’t copy “\(name)”. Check it in Finder."
            case .move: "Neon Ink can’t move “\(name)”. Check it in Finder."
            case .rename: "Neon Ink can’t rename “\(name)”. Check it in Finder."
            case .trash: "Neon Ink can’t move “\(name)” to Trash. Check it in Finder."
            case .restore: "Neon Ink can’t restore “\(name)”. Check it in Finder."
            }
        }
    }
}

struct ItemHistoryConflict: LocalizedError, Equatable, Sendable {
    let path: String
    let destination: String
    let isExistingDocument: Bool

    var errorDescription: String? {
        if isExistingDocument {
            return "“\(path)” is already taken. Choose another name."
        }
        return "Earlier review or reading history in Neon Ink still uses “\(path)”. Choose another name."
    }
}

struct ItemNameConflict: Equatable, Sendable {
    let rejectedName: String
    let conflictingPath: String
    let destinationPath: String
    let isHistoryOnly: Bool
}

extension ItemNameConflict {
    init(rejectedName: String, history: ItemHistoryConflict) {
        self.init(
            rejectedName: rejectedName,
            conflictingPath: history.path,
            destinationPath: history.destination,
            isHistoryOnly: !history.isExistingDocument
        )
    }
}

struct ItemErrorPresentation: Equatable, Sendable {
    let title: String
    let informativeText: String
    var isInformational = false
    var technicalDetails: String?
    var partialCopy: ItemOperationError.PartialCopyDetail?

    var revealURL: URL? { partialCopy?.verifiedStagingURL }
}

extension AppStore {
    static func copyDestination(name: String, directory: String) throws -> String {
        guard !name.isEmpty else { throw ItemOperationError.invalid(.emptyName) }
        guard !name.unicodeScalars.contains("/") else { throw ItemOperationError.invalid(.containsSlash) }
        return directory.isEmpty ? name : directory + "/" + name
    }

    static let moveFolderPickerPrompt = "Review Move…"

    func selectFolderRow(_ id: DocumentID) {
        let selection: SidebarSelection = id.relativePath.isEmpty ? .library(id.libraryID) : .folder(libraryID: id.libraryID, relativePath: id.relativePath)
        selectSidebar(selection)
        // The previous SwiftUI focus can clear during sidebar selection.
        pendingFolderFocus?.cancel()
        pendingFolderFocus = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, selectedSidebar == selection, middlePane == .documents, creation == nil,
                  focusedLibraryItem == nil, !(itemReaderWindow?.firstResponder is NSText) else { return }
            setItemFocus(LibraryTarget(id: id, folder: true), active: true)
        }
    }

    func setItemFocus(_ target: LibraryTarget, active: Bool) {
        if active {
            focusedCollection = nil
            focusedLibraryItem = target
        } else if focusedLibraryItem == target { focusedLibraryItem = nil }
    }

    private func activateItemReader(command: ItemCommand, itemName: String) -> NSWindow? {
        guard canUseWorkspaceCommands else { return nil }
        guard let window = itemReaderWindow, window.isVisible || window.isMiniaturized else {
            showItemError(
                ItemWarning(message: "Open the library window and try again."),
                command: command,
                itemName: itemName,
                destinationFolder: nil
            )
            return nil
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !NSApp.isActive { NSApp.activate() }
        if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        return window
    }

    func chooseFolder(_ id: DocumentID) {
        guard let library = library(for: id.libraryID), activateItemReader(command: .move, itemName: id.fileName) != nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.directoryURL = library.rootURL
        panel.prompt = Self.moveFolderPickerPrompt
        panel.resolvesAliases = false
        let destination = MoveDestination(library: library, source: id, label: libraryLabel(for: library.id))
        panel.delegate = destination
        destination.update(panel)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let directory = try destination.directory(url)
            organize(id, action: .move, directory: directory)
        } catch {
            showItemError(
                error,
                command: .move,
                itemName: id.fileName,
                destinationFolder: libraryLabel(for: library.id)
            )
        }
    }

    func offlineBannerMessage(fileName: String, command: ItemCommand, isCloudOnly: Bool) -> String {
        if isCloudOnly {
            return "Download “\(fileName)” in Finder, then \(command.retryCloudPhrase)."
        }
        return "We can’t open “\(fileName)”. Check it in Finder and try again."
    }

    func itemErrorPresentation(
        for error: Error,
        command: ItemCommand,
        itemName: String,
        destinationFolder: String?
    ) -> ItemErrorPresentation {
        let title = command.failureTitle(for: itemName)
        switch error {
        case ItemOperationError.noReceipt:
            return ItemErrorPresentation(
                title: "“\(itemName)” is in the Trash",
                informativeText: error.localizedDescription,
                isInformational: true
            )
        case ItemOperationError.notDownloaded(let fileName):
            return ItemErrorPresentation(title: title, informativeText: offlineBannerMessage(fileName: fileName, command: command, isCloudOnly: true))
        case ItemOperationError.itemUnavailable(let fileName):
            return ItemErrorPresentation(title: title, informativeText: offlineBannerMessage(fileName: fileName, command: command, isCloudOnly: false))
        case ItemOperationError.unavailable:
            let message: String = switch command {
            case .copy:
                if let destinationFolder {
                    "Check that you can open the original and add files to “\(destinationFolder)”."
                } else {
                    "Check that you can open the original and add files to the destination folder."
                }
            case .rename:
                if let destinationFolder {
                    "Check that you have permission to rename items in “\(destinationFolder)”."
                } else {
                    "Check folder permissions and try again."
                }
            case .move:
                if let destinationFolder {
                    "Check that you have permission to move items into “\(destinationFolder)”."
                } else {
                    "Check folder permissions and try again."
                }
            case .trash:
                "Check folder permissions and make sure the Trash is available."
            case .restore:
                if let destinationFolder {
                    "Check that you have permission to put items back in “\(destinationFolder)” and that the item is still in the Trash."
                } else {
                    "Check folder permissions and make sure the item is still in the Trash."
                }
            }
            return ItemErrorPresentation(title: title, informativeText: message)
        case ItemOperationError.partial(let detail):
            let location = detail.stagingMayRemain ? "Temporary folder: \(detail.stagingRelativePath)\n" : ""
            return ItemErrorPresentation(
                title: title,
                informativeText: error.localizedDescription,
                technicalDetails: "\(location)Cause: \(detail.underlyingDescription)",
                partialCopy: detail
            )
        case ItemOperationError.unsafeItem(let detail):
            let subjectName = (detail.sourcePath as NSString).lastPathComponent
            let offendingName = (detail.offendingPath as NSString).lastPathComponent
            let lead = command.unsafeLead(name: subjectName, isFolder: detail.isSourceFolder)
            let reasonSentence: String
            let technicalReason: String
            switch detail.reason {
            case .symbolicLink:
                reasonSentence = "“\(offendingName)” points to another location on this Mac."
                technicalReason = "Symbolic link"
            case .hardLink:
                reasonSentence = "“\(offendingName)” is the same file in more than one place on this Mac."
                technicalReason = "Hard link"
            case .package:
                reasonSentence = "“\(offendingName)” contains files that macOS treats as a single item."
                technicalReason = "macOS package"
            case .hiddenItem:
                reasonSentence = "“\(offendingName)” is a hidden item."
                technicalReason = "Hidden item"
            case .excludedPath:
                reasonSentence = detail.offendingPath != detail.sourcePath
                    ? "“\(detail.offendingPath)” is set to be skipped in this library."
                    : "“\(offendingName)” is set to be skipped in this library."
                technicalReason = "Excluded path"
            case .unsupportedFile:
                reasonSentence = "“\(offendingName)” is an unsupported file type."
                technicalReason = "Unsupported file type"
            case .unsupportedName:
                reasonSentence = "“\(offendingName)” has a name Neon Ink can’t handle safely."
                technicalReason = "Unsupported filename"
            }
            return ItemErrorPresentation(
                title: title,
                informativeText: "\(lead)\n\n\(reasonSentence)",
                technicalDetails: "Path: \(detail.offendingPath)\nReason: \(technicalReason)"
            )
        default:
            return ItemErrorPresentation(title: title, informativeText: error.localizedDescription)
        }
    }

    func makeItemErrorAlert(_ presentation: ItemErrorPresentation, showingDetails: Bool = false) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = presentation.isInformational ? .informational : .warning
        alert.messageText = presentation.title
        alert.informativeText = presentation.informativeText
        alert.addButton(withTitle: "OK")
        if let details = presentation.technicalDetails, showingDetails {
            let scroll = NSTextView.scrollableTextView()
            scroll.frame.size = NSSize(width: 400, height: 84)
            if let text = scroll.documentView as? NSTextView {
                text.isEditable = false
                text.isSelectable = true
                text.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
                text.string = details
            }
            alert.accessoryView = scroll
        } else if presentation.technicalDetails != nil {
            alert.addButton(withTitle: "Details…")
        }
        if presentation.revealURL != nil { alert.addButton(withTitle: "Show in Finder") }
        return alert
    }

    private func showItemError(
        _ error: Error,
        command: ItemCommand,
        itemName: String,
        destinationFolder: String?
    ) {
        let presentation = itemErrorPresentation(
            for: error,
            command: command,
            itemName: itemName,
            destinationFolder: destinationFolder
        )
        let response = makeItemErrorAlert(presentation).runModal()
        if response == .alertSecondButtonReturn, presentation.technicalDetails != nil {
            guard makeItemErrorAlert(presentation, showingDetails: true).runModal() == .alertSecondButtonReturn else { return }
        } else if response != .alertThirdButtonReturn {
            return
        }
        if let url = presentation.revealURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    func copyNameAlert(suggested: String, conflict: ItemNameConflict) -> (alert: NSAlert, field: NSTextField) {
        let alert = NSAlert()
        alert.messageText = "Name the copy"
        if conflict.isHistoryOnly {
            let subject = conflict.conflictingPath == conflict.destinationPath
                ? conflict.rejectedName
                : conflict.conflictingPath
            alert.informativeText = "Earlier review or reading history in Neon Ink still uses “\(subject)”. Nothing will be replaced."
        } else if conflict.conflictingPath != conflict.destinationPath {
            alert.informativeText = "“\(conflict.conflictingPath)” is already taken. Nothing will be replaced."
        } else {
            alert.informativeText = "“\(conflict.rejectedName)” is taken here. Nothing will be replaced."
        }
        let field = NSTextField(string: suggested)
        field.frame.size = NSSize(width: 320, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Copy")
        alert.addButton(withTitle: "Cancel")
        return (alert, field)
    }

    private func askName(suggested: String, conflict: ItemNameConflict, window: NSWindow) async -> String? {
        let (alert, field) = copyNameAlert(suggested: suggested, conflict: conflict)
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn ? field.stringValue : nil
    }

    func remainingLinksAlert(
        plan: LibraryItemPlan,
        rename: Bool,
        remaining: [String],
        failureReasons: [String: String],
        pending: [String: [LinkImpact.Row]]
    ) -> NSAlert {
        let alert = NSAlert()
        let destination = plan.destination ?? ""
        if rename {
            let newName = (destination as NSString).lastPathComponent
            alert.messageText = "Renamed to “\(newName)”. We couldn’t update every selected link."
        } else {
            alert.messageText = "Moved to “\(destination)”. We couldn’t update every selected link."
        }
        alert.informativeText = "Check the notes below and update those links yourself."
        let details = remaining.map { path in
            let header = if let reason = failureReasons[path], !reason.isEmpty {
                "\(path) — \(reason)"
            } else {
                path
            }
            let links = pending[path, default: []].map { $0.link + " → " + ($0.replacement ?? "") }
            return ([header] + links).joined(separator: "\n")
        }.joined(separator: "\n\n")
        let scroll = NSTextView.scrollableTextView()
        scroll.frame.size = NSSize(width: 420, height: 150)
        if let text = scroll.documentView as? NSTextView {
            text.isEditable = false
            text.isSelectable = true
            text.string = details
        }
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Open First Note")
        alert.addButton(withTitle: "Close")
        return alert
    }

    func handleTrashedWithoutUndo(plan: LibraryItemPlan, recovery: TrashRecovery?) async {
        lastTrashedItem = nil
        itemFeedback.receipt = nil
        itemFeedback.recovery = nil
        itemFeedback.pendingHighlight = nil
        itemFeedback.pendingRestore = nil
        itemFeedback.highlight = nil
        remapSelection(plan, beforeTrash: recovery, presentUndoReceipt: false)
        await reconcileItemChange(plan.library.id)
        finishItemFeedback(plan.library.id)
    }

    private func moveWithReview(
        _ id: DocumentID, in library: LibraryRecord, directory: String, rename: Bool,
        initialTitle: NewNoteTitle?, window: NSWindow
    ) async throws -> (impact: LinkImpact, repairs: Set<Int>, outcome: LinkImpact.MoveResult)? {
        let command = ItemCommand(action: .move, rename: rename)
        if let title = initialTitle {
            // Return can beat the first scan of a new file. Never rename
            // an unrelated file that appeared in its place.
            await lastMonitoringTask?.value
            await humanSaveRescanTasks[id.libraryID]?.value
            await settleNewNoteChanges(id)
            guard let source = latestSnapshotsByLibrary[id.libraryID]?.documents[id],
                  source.filesystemIdentity == title.identity, source.revision == title.revision else {
                throw ItemOperationError.changed
            }
        }
        let model = MoveReview(store: self, library: library, source: id, directory: directory, rename: rename, naming: initialTitle?.id)
        if let title = initialTitle {
            model.stem = title.name
            model.review()
            await model.task?.value
        }
        return try await model.reviewAndCommit {
            if let title = initialTitle {
                guard let impact = model.impact else {
                    title.error = model.error
                    return false
                }
                if impact.skippedItems.isEmpty, impact.rows.allSatisfy({ $0.kind == .unchanged }) {
                    return true
                }
                guard title.allowsLinkReview else { return false }
            }
            return await previewMove(model, window: window, initialTitle: initialTitle)
        } commit: { impact, repairs in
            if let title = initialTitle {
                guard impact.sourceRevision == title.revision,
                      latestSnapshotsByLibrary[id.libraryID]?.documents[id]?.filesystemIdentity == title.identity else {
                    throw ItemWarning(message: "This file changed. Check the note before renaming it.")
                }
            }
            try checkReady(library, naming: repairs.isEmpty ? initialTitle?.id : nil)
            saveImmediately()
            let state = persistence.fileURL
            return try await commitReviewedWrites(in: impact.plan.library.id, moving: impact.plan) { [self] openNote in
                if initialTitle != nil, repairs.isEmpty {
                    // Leave the editor responsive to keystrokes immediately after Return.
                    return try await Task.detached(priority: .userInitiated) {
                        try impact.execute(repairs, stateURL: state, openNote: openNote)
                    }.value
                }
                return try await performItemWrite(window: window, command: command, name: id.fileName) {
                    try impact.execute(repairs, stateURL: state, openNote: openNote)
                }
            }
        }
    }

    func organize(_ id: DocumentID, action: LibraryItemPlan.Action, directory: String = "", rename: Bool = false,
                  initialTitle: NewNoteTitle? = nil) {
        guard !organizingItem, creation == nil, let library = library(for: id.libraryID) else { return }
        let command = ItemCommand(action: action, rename: rename)
        let destinationFolder = directory.isEmpty ? libraryLabel(for: library.id) : directory
        if let snapshot = latestSnapshotsByLibrary[id.libraryID], snapshot.isAwaitingContent(id) {
            let isCloudOnly = snapshot.cloudDocuments[id] != nil
            showBanner(offlineBannerMessage(fileName: id.fileName, command: command, isCloudOnly: isCloudOnly), kind: .warning)
            return
        }
        // A title can lose focus as the user switches apps. Don't activate
        // the workspace again just to finish an inline rename.
        guard let window = initialTitle == nil ? activateItemReader(command: command, itemName: id.fileName) : itemReaderWindow else { return }
        itemFeedback.pendingAnnouncement = nil
        organizingItem = true
        initialTitle?.submitting = true
        let work = Task {
            defer {
                organizingItem = false
                initialTitle?.submitting = false
                if initialTitle != nil { sourceEditor.session.pendingFileMove = nil }
            }
            do {
                var name = id.fileName
                let plan: LibraryItemPlan
                let review: (LinkImpact, Set<Int>)?
                let remaining: [String]
                let failureReasons: [String: String]
                let recovery: TrashRecovery?
                if action == .move {
                    recovery = nil
                    guard rename || directory != id.directoryPath else { return }
                    let result = try await moveWithReview(id, in: library, directory: directory, rename: rename,
                                                          initialTitle: initialTitle, window: window)
                    guard let result else {
                        // Cancelling review keeps the current name. Only an
                        // actionable inline error should leave the title open.
                        if let initialTitle, initialTitle.error == nil, newNoteTitle === initialTitle {
                            newNoteTitle = nil
                        }
                        return
                    }
                    review = (result.impact, result.repairs)
                    plan = result.impact.plan
                    remaining = result.outcome.remaining
                    failureReasons = result.outcome.failureReasons
                } else {
                    review = nil
                    while true {
                        let target = action == .trash ? nil : try Self.copyDestination(name: name, directory: directory)
                        let conflict: ItemNameConflict
                        do {
                            let candidate = try await Task.detached {
                                try LibraryItemPlan(library: library, source: id.relativePath, action: action, destination: target)
                            }.value
                            try await checkHistory(candidate)
                            plan = candidate
                            break
                        } catch ItemOperationError.occupied where action == .copy {
                            conflict = ItemNameConflict(
                                rejectedName: name,
                                conflictingPath: target ?? name,
                                destinationPath: target ?? name,
                                isHistoryOnly: false
                            )
                        } catch let history as ItemHistoryConflict where action == .copy {
                            conflict = ItemNameConflict(rejectedName: name, history: history)
                        }
                        let folder = latestSnapshotsByLibrary[id.libraryID]?.documents[id] == nil
                        let ext = folder ? "" : (name as NSString).pathExtension
                        let base = folder ? name : (name as NSString).deletingPathExtension
                        let suggested = base + " copy" + (ext.isEmpty ? "" : "." + ext)
                        guard let value = await askName(suggested: suggested, conflict: conflict, window: window) else { return }
                        name = value
                    }
                    if action == .trash, await confirmationAlert(plan).beginSheetModal(for: window) != .alertFirstButtonReturn { return }
                    try checkReady(library)
                    saveImmediately()
                    let state = persistence.fileURL
                    recovery = action == .trash ? TrashRecovery(plan: plan, store: self) : nil
                    do {
                        let receipt = try await performItemWrite(window: window, command: command, name: id.fileName) {
                            try plan.execute(stateURL: state)
                        }
                        if let receipt { lastTrashedItem = receipt }
                    } catch ItemOperationError.noReceipt where action == .trash {
                        await handleTrashedWithoutUndo(plan: plan, recovery: recovery)
                        showItemError(
                            ItemOperationError.noReceipt,
                            command: .trash,
                            itemName: id.fileName,
                            destinationFolder: destinationFolder
                        )
                        return
                    }
                    remaining = []
                    failureReasons = [:]
                }
                itemFeedback.receipt = nil
                itemFeedback.pendingHighlight = nil
                itemFeedback.pendingRestore = nil
                itemFeedback.highlight = nil
                if action == .trash { remapSelection(plan, beforeTrash: recovery) }
                if action != .trash { expandDestination(libraryID: id.libraryID, directory: directory) }
                if action == .copy { presentCopy(plan) }
                await reconcileItemChange(id.libraryID)
                if initialTitle != nil { await settleNewNoteChanges(id) }
                finishItemFeedback(id.libraryID)
                itemFeedback.queueAnnouncement()
                if !remaining.isEmpty {
                    let pending = review.map { $0.0.selected($0.1) } ?? [:]
                    let alert = remainingLinksAlert(
                        plan: plan,
                        rename: rename,
                        remaining: remaining,
                        failureReasons: failureReasons,
                        pending: pending
                    )
                    if await alert.beginSheetModal(for: window) == .alertFirstButtonReturn {
                        openDocument(DocumentID(libraryID: id.libraryID, relativePath: remaining[0]), recordHistory: true)
                    }
                }
            } catch {
                if let title = initialTitle {
                    title.error = itemErrorPresentation(for: error, command: command, itemName: id.fileName,
                                                        destinationFolder: destinationFolder).informativeText
                    return
                }
                showItemError(
                    error,
                    command: command,
                    itemName: id.fileName,
                    destinationFolder: destinationFolder
                )
            }
        }
        if initialTitle != nil { sourceEditor.session.pendingFileMove = work }
    }

    /// Keep typing and clicks out of the reader during the commit without
    /// flashing a sheet on ordinary renames. Await dismissal before reporting errors.
    /// Only an explicit repair of the version in front of the writer can
    /// advance its read position. Leave unseen and already-unread notes alone.
    func commitReviewedWrites(
        in libraryID: UUID, moving plan: LibraryItemPlan? = nil,
        execute: @escaping @MainActor (String?) async throws -> LinkImpact.MoveResult
    ) async throws -> LinkImpact.MoveResult {
        let open = currentDocumentID.flatMap { $0.libraryID == libraryID ? $0 : nil }
        let outcomeTask = Task<LinkImpact.MoveResult, Error> {
            let result = try await execute(open?.relativePath)
            // Remap the selection before the monitor can discard the old folder.
            defer { if let plan { remapSelection(plan) } }
            guard let open, currentDocumentID == open, let saved = result.openNote,
                  saved.write.libraryID == open.libraryID, saved.write.path == open.relativePath,
                  let previous = saved.write.previousRevision, previous == currentDocumentRevision,
                  let identity = saved.write.filesystemIdentity else {
                return result
            }
            let receipt = EditorSaveReceipt(revision: saved.write.revision, data: saved.data, identity: identity)
            // Mark Read keeps a comparison available from the menu. Dismissing
            // the banner doesn't mark it read. Prefer the actual read generation.
            let wasRead: Bool
            if let state = currentDocumentReviewState, state.lastReadRevision != nil {
                wasRead = state.id == open && state.currentRevision == previous && state.isCurrentRevisionRead
            } else {
                wasRead = currentDocumentComparison == nil
            }
            if wasRead { pendingEditorSaves[open] = receipt }
            await sourceEditor.reloadAfterLinkRepair(open, saved: receipt)
            if currentDocumentID == open {
                reloadCurrentDocumentPreservingAnchor(for: open)
                await loadTask?.value
            }
            return result
        }
        pendingMove = (libraryID, outcomeTask)
        defer { pendingMove = nil }
        return try await outcomeTask.value
    }

    private func performItemWrite<Result: Sendable>(
        window: NSWindow, command: ItemCommand, name: String, operation: @escaping @Sendable () throws -> Result
    ) async throws -> Result {
        guard window.isKeyWindow, window.attachedSheet == nil else {
            throw ItemWarning(message: "Return to the library window and try again.")
        }
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
            event.window === window ? nil : event
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        var panel: NSPanel?
        let presentation = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard !Task.isCancelled, window.attachedSheet == nil else { return }
            let sheet = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 70), styleMask: [.titled], backing: .buffered, defer: false)
            sheet.title = command.progressTitle(for: name)
            let progress = NSProgressIndicator(frame: NSRect(x: 20, y: 25, width: 260, height: 18))
            progress.startAnimation(nil)
            sheet.contentView?.addSubview(progress)
            panel = sheet
            _ = await window.beginSheet(sheet)
        }
        let result = await Task.detached(priority: .userInitiated, operation: operation).result
        presentation.cancel()
        if let panel { window.endSheet(panel) }
        await presentation.value
        return try result.get()
    }

    func checkReady(_ original: LibraryRecord, naming: DocumentID? = nil, skipping: Set<String> = []) throws {
        let id = original.id
        guard let live = library(for: id), live.rootPath == original.rootPath, live.rootIdentity == original.rootIdentity,
              live.exclusions == original.exclusions, live.pendingReviewReset == nil,
              latestSnapshotsByLibrary[id]?.scannedRootIdentity != nil, pendingItemScans[id] == nil, applyingItemScans[id, default: 0] == 0,
              live.rootIdentity != nil else { throw ItemOperationError.changed }
        let blocker = sourceEditor.fileOperationBlocker(for: id, naming: naming)
        let editingSkippedNote: Bool
        if case .activeUnsavedEdits(let note) = blocker {
            editingSkippedNote = skipping.contains(note.relativePath)
        } else {
            editingSkippedNote = false
        }
        guard blocker == nil || editingSkippedNote,
              !(currentDocumentID?.libraryID == id && documentReview.state.operations.hasInFlightOperations), !pendingEditorSaves.keys.contains(where: { $0.libraryID == id }) else {
            throw ItemWarning(message: "Finish editing and wait for saves to complete before trying again.")
        }
    }

    func checkHistory(_ plan: LibraryItemPlan, naming: DocumentID? = nil, agent: NoteMovePaths? = nil) async throws {
        try checkReady(plan.library, naming: naming)
        let id = plan.library.id
        guard let snapshot = latestSnapshotsByLibrary[id], plan.matchesSnapshot(snapshot) else { throw ItemOperationError.changed }
        // Agents already did a stricter read-only draft check. Never run
        // draft migration or recovery as a side effect of their preview.
        if agent == nil { try await editorDraftStore.checkDrafts(for: plan, snapshot: snapshot) }
        guard let destination = plan.destination else { return }
        guard let revisionReviewStore, let reviewInboxStore else {
            throw ItemWarning(message: "Review history is unavailable. Check the review storage warning before continuing.")
        }
        let notes = try await Set(privateNoteStore.allNotes(in: id).map(\.documentID))
        let threads = try await Set(sharedCommentStore.allThreads(in: id).map(\.documentID))
        if let agent {
            guard !snapshot.documents.keys.contains(where: agent.occupiesDestination),
                  !notes.contains(where: agent.occupiesDestination), !threads.contains(where: agent.occupiesDestination),
                  await !revisionReviewStore.hasHistoryAtDestination(agent),
                  await !reviewInboxStore.hasHistoryAtDestination(agent),
                  try await !readingPositions.conflicts(with: agent) else {
                throw ItemHistoryConflict(path: agent.destination, destination: destination, isExistingDocument: false)
            }
            return
        }
        for path in plan.mapping.values.sorted() where DocumentFormat.from(fileExtension: (path as NSString).pathExtension) != nil {
            let target = DocumentID(libraryID: id, relativePath: path)
            if snapshot.documents[target] != nil {
                throw ItemHistoryConflict(path: path, destination: destination, isExistingDocument: true)
            }
            let tracked = await revisionReviewStore.hasTrackedRecord(for: target)
            let review = await reviewInboxStore.documentState(for: target)
            guard !notes.contains(target), !threads.contains(target), tracked == false, review == nil,
                  try await !hasReadingPosition(target) else {
                throw ItemHistoryConflict(path: path, destination: destination, isExistingDocument: false)
            }
        }
    }

    func confirmationAlert(_ plan: LibraryItemPlan) -> NSAlert {
        let alert = NSAlert()
        let label = libraryLabel(for: plan.library.id)
        let source = label == plan.library.displayName ? plan.source : label + " / " + plan.source
        alert.messageText = "Move “\(source)” to Trash?"
        alert.informativeText = "Until you quit Neon Ink, you can undo the last move to Trash. Undo brings back files only. You may lose approvals, versions saved for comparison and Inbox requests. Shared comments stay hidden."
        if plan.isFolder, plan.paths.count <= 1 {
            alert.informativeText += "\n\nThis folder is empty."
        } else if plan.isFolder {
            let paths = plan.paths.dropFirst()
            if paths.count == 1 {
                alert.informativeText += "\n\n1 item will move to Trash. That includes any files Neon Ink normally skips."
            } else {
                alert.informativeText += "\n\nAll \(paths.count) items will move to Trash. That includes any files Neon Ink normally skips."
            }
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 180))
            scroll.hasVerticalScroller = true
            let view = NSTextView(frame: scroll.bounds)
            view.isEditable = false
            view.string = paths.map { String($0.unicodeScalars.dropFirst(plan.source.unicodeScalars.count + 1)) }.joined(separator: "\n")
            view.isVerticallyResizable = true
            scroll.documentView = view
            alert.accessoryView = scroll
        }
        alert.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        return alert
    }

    func remapSelection(_ plan: LibraryItemPlan, beforeTrash: TrashRecovery? = nil, presentUndoReceipt: Bool = true) {
        let mapping = plan.mapping
        let id = plan.library.id
        if plan.action == .move { remapFavorites(plan, recovery: nil) }
        if plan.isFolder, plan.action == .move {
            remapNoteLocations(for: plan.library, paths: mapping)
        }
        if plan.action == .trash {
            let recovery = beforeTrash ?? TrashRecovery(plan: plan, store: self)
            remapFavorites(plan, recovery: presentUndoReceipt ? recovery : nil)
            if let open = recovery.open, currentDocumentID == open {
                clearActiveDocument()
            }
            if presentUndoReceipt {
                presentTrash(recovery)
            } else if recovery.returnToItem {
                invalidateItemFocus()
                selectedSidebar = recovery.remainingScope
                expandDestination(libraryID: recovery.target.id.libraryID, directory: recovery.target.id.directoryPath)
                itemFeedback.focusRequest = recovery.parentTarget
            }
        }
        if let (token, copied) = LibraryTransfer.copied, copied.libraryID == id, plan.paths.contains(copied.relativePath) {
            LibraryTransfer.clipboard.copied = mapping[copied.relativePath].map { (token, DocumentID(libraryID: id, relativePath: $0)) }
        }
        let prefix = id.uuidString + "::"
        for path in plan.paths where expandedFolderIDs.remove(prefix + path) != nil {
            if let new = mapping[path] { expandedFolderIDs.insert(prefix + new) }
        }
        if plan.action == .move, let note = welcomeFlow.tour?.origin.entry?.documentID,
           note.libraryID == id, let path = mapping[note.relativePath] {
            let renamed = [note: DocumentID(libraryID: id, relativePath: path)]
            history.remap(renamed)
            welcomeFlow.tour?.origin.entry?.remap(renamed)
        }
        if plan.action != .copy, case .folder(id, let path) = welcomeFlow.tour?.origin.sidebar, plan.paths.contains(path) {
            welcomeFlow.tour?.origin.sidebar = mapping[path].map { .folder(libraryID: id, relativePath: $0) } ?? .library(id)
        }
        if case .folder(id, let path) = selectedSidebar, plan.paths.contains(path) {
            reconcileSidebar(mapping[path].map { .folder(libraryID: id, relativePath: $0) } ?? .library(id))
            if path == plan.source, let moved = mapping[path], noteDrafts.active == nil, middlePane == .documents {
                itemFeedback.pendingFolderSelection = DocumentID(libraryID: id, relativePath: moved)
            }
        }
        if let cursor = documentsCursor, cursor.libraryID == id, plan.paths.contains(cursor.relativePath) {
            documentsCursor = mapping[cursor.relativePath].map { DocumentID(libraryID: id, relativePath: $0) }
        }
    }

    /// A second operation must not collapse a copy followed by a deletion into
    /// one content-based rename. Wait for the monitor and gate on its applied snapshot.
    func reconcileItemChange(_ id: UUID) async {
        let requested = pendingEditorSaves.filter { $0.key.libraryID == id }
        let paths = Set(requested.keys.map(\.relativePath))
        var result = await changeMonitor.rescan(libraryID: id, forceFullHash: false, dirtyRelativePaths: paths)
        for _ in 0..<2 {
            guard case .failure(.cancelled) = result else { break }
            result = await changeMonitor.rescan(libraryID: id, forceFullHash: false, dirtyRelativePaths: paths)
        }
        guard case .success(let outcome) = result else {
            pendingItemScans[id] = latestSnapshotsByLibrary[id]
            scanLibrary(id: id)
            showBanner("The files changed on disk. Refresh the library before continuing.", kind: .warning)
            return
        }
        await finishEditorSaveScan(result, requested: requested)
        if let current = latestSnapshotsByLibrary[id], current.capturedAt < outcome.snapshot.capturedAt,
           !current.hasSameItemInventory(as: outcome.snapshot) {
            pendingItemScans[id] = outcome.snapshot
        }
    }

    func undoTrash() {
        guard !organizingItem, creation == nil, let receipt = lastTrashedItem, let library = library(for: receipt.libraryID) else { return }
        let itemName = (receipt.source as NSString).lastPathComponent
        let parentPath = (receipt.source as NSString).deletingLastPathComponent
        let destinationFolder = parentPath.isEmpty ? libraryLabel(for: library.id) : parentPath
        guard let window = activateItemReader(command: .restore, itemName: itemName) else { return }
        itemFeedback.pendingAnnouncement = nil
        organizingItem = true
        Task {
            defer { organizingItem = false }
            do {
                try checkReady(library)
                guard receipt.matches(library) else { throw ItemOperationError.changed }
                let state = persistence.fileURL
                try await performItemWrite(window: window, command: .restore, name: itemName) { try receipt.restore(stateURL: state) }
                restoreTrashedFavorites()
                lastTrashedItem = nil
                itemFeedback.receipt = nil
                itemFeedback.pendingRestore = itemFeedback.recovery
                itemFeedback.recovery = nil
                await reconcileItemChange(library.id)
                finishItemFeedback(library.id)
            } catch {
                showItemError(
                    error,
                    command: .restore,
                    itemName: itemName,
                    destinationFolder: destinationFolder
                )
            }
        }
    }
}

private struct ItemWarning: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
