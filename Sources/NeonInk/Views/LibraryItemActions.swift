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

    /// A menu assembled before navigation may still receive its key equivalent.
    private var available: Bool {
        !requiresFocus || (store.focusedLibraryItem == target && !(store.itemReaderWindow?.firstResponder is NSText))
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
            }.keyboardShortcut("e", modifiers: [.command, .shift])
            Button("Move To…", systemImage: "folder") {
                guard available else { return }
                store.chooseFolder(target.id)
            }.keyboardShortcut("j", modifiers: [.command, .shift])
            Divider()
            Button("Move to Trash…", systemImage: "trash", role: .destructive) {
                guard available else { return }
                store.organize(target.id, action: .trash)
            }.keyboardShortcut(.delete, modifiers: .command)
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
                if folder && store.focusedLibraryItem == target {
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

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard let window else { return }
            store?.itemReaderWindow = window
            // AppKit routes Edit commands before SwiftUI's key handlers. Handle
            // only the focused tree/list item and leave all text responders alone.
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
                // A click may activate a SwiftUI button without publishing a FocusState change.
                // Drop the old target before the new button or text control handles the event.
                if event.window === self?.window, event.type == .leftMouseDown || event.keyCode == 48 { // Tab
                    self?.store?.invalidateItemFocus()
                    return event
                }
                guard let self, let window = self.window, event.window === window, window.isKeyWindow,
                      window.attachedSheet == nil, !(window.firstResponder is NSText),
                      let store = self.store, let target = store.focusedLibraryItem,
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

extension AppStore {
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
        if active { focusedLibraryItem = target }
        else if focusedLibraryItem == target { focusedLibraryItem = nil }
    }

    private func activateItemReader() -> NSWindow? {
        guard let window = itemReaderWindow, window.isVisible || window.isMiniaturized else {
            showItemError(ItemWarning(message: "Open the library window and try again."))
            return nil
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !NSApp.isActive { NSApp.activate() }
        if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        return window
    }

    func chooseFolder(_ id: DocumentID) {
        guard let library = library(for: id.libraryID), activateItemReader() != nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.directoryURL = library.rootURL
        panel.prompt = "Move"
        panel.resolvesAliases = false
        let destination = MoveDestination(library: library, source: id, label: libraryLabel(for: library.id))
        panel.delegate = destination
        destination.update(panel)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let directory = try destination.directory(url)
            organize(id, action: .move, directory: directory)
        } catch { showItemError(error) }
    }

    private func showItemError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Couldn’t organize this item"
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    private func askName(_ name: String, window: NSWindow) async -> String? {
        let alert = NSAlert()
        alert.messageText = "Choose another name"
        alert.informativeText = "An item or its history already uses this name. Nothing will be replaced."
        let field = NSTextField(string: name)
        field.frame.size = NSSize(width: 320, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn ? field.stringValue : nil
    }

    func organize(_ id: DocumentID, action: LibraryItemPlan.Action, directory: String = "", rename: Bool = false) {
        guard !organizingItem, creation == nil, let library = library(for: id.libraryID) else { return }
        if latestSnapshotsByLibrary[id.libraryID]?.isAwaitingContent(id) == true {
            showBanner("Make “\(id.fileName)” available on this Mac before organizing it.", kind: .warning)
            return
        }
        guard let window = activateItemReader() else { return }
        itemFeedback.pendingAnnouncement = nil
        organizingItem = true
        Task {
            defer { organizingItem = false }
            do {
                var name = id.fileName
                let plan: LibraryItemPlan
                let review: (LinkImpact, Set<Int>)?
                if action == .move {
                    guard rename || directory != id.directoryPath else { return }
                    guard let result = await previewMove(id, library: library, directory: directory, rename: rename, window: window) else { return }
                    review = result
                    plan = result.0.plan
                } else {
                    review = nil
                    while true {
                        guard !name.unicodeScalars.contains("/") else { throw ItemOperationError.invalid }
                        let target = action == .trash ? nil : (directory.isEmpty ? name : directory + "/" + name)
                        do {
                            let candidate = try await Task.detached {
                                try LibraryItemPlan(library: library, source: id.relativePath, action: action, destination: target)
                            }.value
                            try await checkHistory(candidate)
                            plan = candidate
                            break
                        } catch ItemOperationError.occupied {
                            let folder = latestSnapshotsByLibrary[id.libraryID]?.documents[id] == nil
                            let ext = folder ? "" : (name as NSString).pathExtension
                            let base = folder ? name : (name as NSString).deletingPathExtension
                            guard let value = await askName(base + " copy" + (ext.isEmpty ? "" : "." + ext), window: window) else { return }
                            name = value
                        }
                    }
                }
                if action == .trash, await confirmationAlert(plan).beginSheetModal(for: window) != .alertFirstButtonReturn { return }
                try checkReady(library)
                saveImmediately()
                let state = persistence.fileURL
                let recovery = action == .trash ? TrashRecovery(plan: plan, store: self) : nil
                let remaining: [String]
                if let (impact, repairs) = review {
                    remaining = try await commitReviewedMove(plan) { [self] openNote in
                        try await performItemWrite(window: window, name: id.fileName) {
                            try impact.execute(repairs, stateURL: state, openNote: openNote)
                        }
                    }
                } else {
                    let receipt = try await performItemWrite(window: window, name: id.fileName) {
                        try plan.execute(stateURL: state)
                    }
                    if let receipt { lastTrashedItem = receipt }
                    remaining = []
                }
                itemFeedback.receipt = nil
                itemFeedback.pendingHighlight = nil
                itemFeedback.pendingRestore = nil
                itemFeedback.highlight = nil
                if action == .trash { remapSelection(plan, beforeTrash: recovery) }
                if action != .trash { expandDestination(libraryID: id.libraryID, directory: directory) }
                if action == .copy { presentCopy(plan) }
                try await reconcileItemChange(id.libraryID)
                finishItemFeedback(id.libraryID)
                itemFeedback.queueAnnouncement()
                if !remaining.isEmpty {
                    let alert = NSAlert()
                    alert.messageText = "Moved to “\(plan.destination ?? "")”. Some links still need attention."
                    alert.informativeText = "The move is complete. Check for edits, drafts or permission changes before updating these links manually."
                    let pending = review.map { $0.0.selected($0.1) } ?? [:]
                    let details = remaining.map { path in
                        let links = pending[path, default: []].map { $0.link + " → " + ($0.replacement ?? "") }
                        return ([path] + links).joined(separator: "\n")
                    }.joined(separator: "\n\n")
                    let scroll = NSTextView.scrollableTextView()
                    scroll.frame.size = NSSize(width: 400, height: 140)
                    if let text = scroll.documentView as? NSTextView {
                        text.isEditable = false
                        text.string = details
                    }
                    alert.accessoryView = scroll
                    alert.addButton(withTitle: "Open First Note")
                    alert.addButton(withTitle: "Close")
                    if await alert.beginSheetModal(for: window) == .alertFirstButtonReturn {
                        openDocument(DocumentID(libraryID: id.libraryID, relativePath: remaining[0]), recordHistory: true)
                    }
                }
            } catch { showItemError(error) }
        }
    }

    /// Keep typing and clicks out of the reader during the commit without
    /// flashing a sheet on ordinary renames. Await dismissal before reporting errors.
    /// Only an explicit repair of the version in front of the writer can
    /// advance its read position. Leave unseen and already-unread notes alone.
    func commitReviewedMove(_ plan: LibraryItemPlan, execute: @escaping @MainActor (String?) async throws -> LinkImpact.MoveResult) async throws -> [String] {
        let libraryID = plan.library.id
        let open = currentDocumentID.flatMap { $0.libraryID == libraryID ? $0 : nil }
        let task = Task {
            let result = try await execute(open?.relativePath)
            // Remap the selection before the monitor can discard the old folder.
            defer { remapSelection(plan) }
            guard let open, currentDocumentID == open, let saved = result.openNote,
                  saved.write.libraryID == open.libraryID, saved.write.path == open.relativePath,
                  let previous = saved.write.previousRevision, previous == currentDocumentRevision,
                  let identity = saved.write.filesystemIdentity else { return result.remaining }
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
                reloadCurrentDocumentPreservingAnchor(for: open, expectedRevision: saved.write.revision)
                await loadTask?.value
            }
            return result.remaining
        }
        pendingMove = (libraryID, task)
        defer { pendingMove = nil }
        return try await task.value
    }

    private func performItemWrite<Result: Sendable>(
        window: NSWindow, name: String, operation: @escaping @Sendable () throws -> Result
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
            sheet.title = "Organizing “\(name)”…"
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

    private func checkReady(_ original: LibraryRecord) throws {
        let id = original.id
        guard let live = library(for: id), live.rootPath == original.rootPath, live.rootIdentity == original.rootIdentity,
              live.exclusions == original.exclusions, live.pendingReviewReset == nil,
              latestSnapshotsByLibrary[id]?.scannedRootIdentity != nil, pendingItemScans[id] == nil, applyingItemScans[id, default: 0] == 0,
              live.rootIdentity != nil else { throw ItemOperationError.changed }
        guard libraryRemovalBlocker(for: id) == nil,
              !(currentDocumentID?.libraryID == id && documentReview.state.operations.hasInFlightOperations), !pendingEditorSaves.keys.contains(where: { $0.libraryID == id }) else {
            throw ItemWarning(message: "Finish editing and wait for saves to complete before organizing this library.")
        }
    }

    func checkHistory(_ plan: LibraryItemPlan) async throws {
        try checkReady(plan.library)
        let id = plan.library.id
        guard let snapshot = latestSnapshotsByLibrary[id], plan.matchesSnapshot(snapshot) else { throw ItemOperationError.changed }
        try await editorDraftStore.checkDrafts(for: plan, snapshot: snapshot)
        guard plan.destination != nil else { return }
        guard let revisionReviewStore, let reviewInboxStore else {
            throw ItemWarning(message: "Review history is unavailable. Check the review storage warning before organizing files.")
        }
        let notes = try await Set(privateNoteStore.allNotes(in: id).map(\.documentID))
        let threads = try await Set(sharedCommentStore.allThreads(in: id).map(\.documentID))
        for path in plan.mapping.values where DocumentFormat.from(fileExtension: (path as NSString).pathExtension) != nil {
            let target = DocumentID(libraryID: id, relativePath: path)
            let tracked = await revisionReviewStore.hasTrackedRecord(for: target)
            let review = await reviewInboxStore.documentState(for: target)
            guard !notes.contains(target), !threads.contains(target), tracked == false, review == nil,
                  plan.library.readingPositions[path] == nil, snapshot.documents[target] == nil else {
                throw ItemOperationError.occupied
            }
        }
    }

    func confirmationAlert(_ plan: LibraryItemPlan) -> NSAlert {
        let alert = NSAlert()
        let label = libraryLabel(for: plan.library.id)
        let source = label == plan.library.displayName ? plan.source : label + " / " + plan.source
        alert.messageText = "Move “\(source)” to Trash?"
        alert.informativeText = "Undo restores files only, for the last item moved to Trash this session. Approvals, review baselines and Inbox requests may be lost. Shared comments stay hidden."
        if plan.isFolder, plan.paths.count <= 1 {
            alert.informativeText += "\n\nThis folder is empty."
        } else if plan.isFolder {
            let paths = plan.paths.dropFirst()
            let count = paths.count == 1 ? "1 item" : "\(paths.count) items"
            alert.informativeText += "\n\n\(count), including hidden and excluded files"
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

    func remapSelection(_ plan: LibraryItemPlan, beforeTrash: TrashRecovery? = nil) {
        let mapping = plan.mapping
        let id = plan.library.id
        if plan.isFolder, plan.action == .move {
            remapNoteLocations(for: plan.library, paths: mapping)
        }
        if plan.action == .trash {
            let recovery = beforeTrash ?? TrashRecovery(plan: plan, store: self)
            if let open = recovery.open, currentDocumentID == open {
                clearActiveDocument()
            }
            presentTrash(recovery)
        }
        if let (token, copied) = LibraryTransfer.copied, copied.libraryID == id, plan.paths.contains(copied.relativePath) {
            LibraryTransfer.clipboard.copied = mapping[copied.relativePath].map { (token, DocumentID(libraryID: id, relativePath: $0)) }
        }
        let prefix = id.uuidString + "::"
        for path in plan.paths where expandedFolderIDs.remove(prefix + path) != nil {
            if let new = mapping[path] { expandedFolderIDs.insert(prefix + new) }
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
    func reconcileItemChange(_ id: UUID) async throws {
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
        guard let window = activateItemReader() else { return }
        itemFeedback.pendingAnnouncement = nil
        organizingItem = true
        Task {
            defer { organizingItem = false }
            do {
                try checkReady(library)
                guard receipt.matches(library) else { throw ItemOperationError.changed }
                let state = persistence.fileURL
                try await performItemWrite(window: window, name: receipt.source) { try receipt.restore(stateURL: state) }
                lastTrashedItem = nil
                itemFeedback.receipt = nil
                itemFeedback.pendingRestore = itemFeedback.recovery
                itemFeedback.recovery = nil
                try await reconcileItemChange(library.id)
                finishItemFeedback(library.id)
            } catch { showItemError(error) }
        }
    }
}

private struct ItemWarning: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
