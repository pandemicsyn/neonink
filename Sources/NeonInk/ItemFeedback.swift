import AppKit
import NeonInkCore
import SwiftUI

struct ItemReceipt: Identifiable {
    let id = UUID()
    let target: LibraryTarget
    let trash: Bool
    let detail: String
    var announcement: String {
        let id = target.id
        let parent = id.directoryPath
        if trash {
            let origin = parent.isEmpty ? "" : " from \(parent)"
            return "Moved \(id.fileName)\(origin) to Trash. \(detail) Undo Move to Trash is available."
        }
        let destination = parent.isEmpty ? "" : " to \(parent)"
        return "Copied \(id.fileName)\(destination). \(detail). Show in Library is available."
    }

    var title: String { trash ? "Moved \(target.id.fileName) to Trash" : "Copied \(target.id.fileName)" }
}

struct TrashRecovery {
    let target: LibraryTarget
    let open: DocumentID?
    let reader: DocumentID?
    let favorites: [DocumentID: DocumentFavorite]
    let originalScope: SidebarSelection
    let remainingScope: SidebarSelection
    let returnToItem: Bool
    let filter: String

    @MainActor init(plan: LibraryItemPlan, store: AppStore) {
        let id = DocumentID(libraryID: plan.library.id, relativePath: plan.source)
        target = LibraryTarget(id: id, folder: plan.isFolder)
        let paths = Set(plan.paths)
        // Capture before the write. The watcher may see the deletion before Trash returns.
        favorites = store.favorites.filter { $0.key.libraryID == id.libraryID && paths.contains($0.key.relativePath) }
        open = store.currentDocumentID.flatMap { $0.libraryID == id.libraryID && paths.contains($0.relativePath) ? $0 : nil }
        reader = open == nil ? store.currentDocumentID : nil
        originalScope = store.selectedSidebar
        let selected: Bool
        if case .folder(id.libraryID, let path) = store.selectedSidebar { selected = paths.contains(path) }
        else { selected = false }
        remainingScope = selected
            ? (id.directoryPath.isEmpty ? .library(id.libraryID) : .folder(libraryID: id.libraryID, relativePath: id.directoryPath))
            : originalScope
        returnToItem = store.noteDrafts.active == nil && store.middlePane == .documents && (selected || open != nil || store.focusedLibraryItem == target)
        filter = store.listFilterQuery
    }

    var parentTarget: LibraryTarget {
        LibraryTarget(id: DocumentID(libraryID: target.id.libraryID, relativePath: target.id.directoryPath), folder: true)
    }
}

@MainActor @Observable
final class ItemFeedback {
    var generation = 0
    var filterFocused = false
    /// Outline the focused sidebar row while someone moves with the keyboard. A click still
    /// focuses its row for file commands, but the selection already shows where it went.
    private(set) var showsFocus = false

    func noteInput(_ event: NSEvent) {
        let shows: Bool
        switch event.type {
        case .leftMouseDown: shows = false
        case .keyDown where !event.modifierFlags.contains(.command): shows = true
        default: return
        }
        if showsFocus != shows { showsFocus = shows }
    }

    var receipt: ItemReceipt? {
        didSet { pendingAnnouncement = nil }
    }

    var pendingAnnouncement: UUID?
    private var announcementDeadline = ContinuousClock.now

    /// Start the short speech window after the initial rescan, even for large copies.
    /// A recovery scan can still enable the action, but late reconnects stay quiet.
    func queueAnnouncement(now: ContinuousClock.Instant = .now) {
        guard let receipt else { return }
        announcementDeadline = now + .seconds(8)
        pendingAnnouncement = receipt.id
    }

    func consumeAnnouncement(_ id: UUID) -> String? {
        guard pendingAnnouncement == id, receipt?.id == id else { return nil }
        pendingAnnouncement = nil
        return ContinuousClock.now < announcementDeadline ? receipt?.announcement : nil
    }

    var recovery: TrashRecovery?
    var pendingRestore: TrashRecovery?
    var highlight: LibraryTarget?
    var focusRequest: LibraryTarget?
    var pendingHighlight: LibraryTarget?
    var pendingFolderSelection: DocumentID?
    var flashTask: Task<Void, Never>?
}

extension AppStore {
    /// Explicit navigation relinquishes the return location. The on-disk
    /// receipt remains available through Library even after leaving this pane.
    func leaveItemContext() {
        invalidateItemFocus()
        itemFeedback.recovery = nil
        itemFeedback.pendingRestore = nil
    }

    func invalidateItemFocus() {
        pendingFolderFocus?.cancel()
        focusedLibraryItem = nil
        focusedCollection = nil
        collectionRequest = nil
        itemFeedback.focusRequest = nil
        itemFeedback.pendingFolderSelection = nil
        itemFeedback.generation &+= 1
    }

    func itemValue(for target: LibraryTarget) -> String {
        var parts = target.folder ? [target.id.relativePath] : []
        if !target.folder, noteDrafts.active == nil, currentDocumentID == target.id { parts.append("Currently open") }
        if !target.folder, isFavorite(target.id) { parts.append("Favorite") }
        if focusedLibraryItem == target { parts.append("File commands") }
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    func presentCopy(_ plan: LibraryItemPlan) {
        guard let path = plan.destination else { return }
        let counts = plan.copiedFiles
        let detail = [(counts.notes, "note"), (counts.pages, "HTML page"), (counts.other, "other file")]
            .compactMap { count, noun in count == 0 ? nil : "\(count) \(noun)\(count == 1 ? "" : "s")" }
        let target = LibraryTarget(id: DocumentID(libraryID: plan.library.id, relativePath: path), folder: plan.isFolder)
        itemFeedback.pendingHighlight = target
        itemFeedback.receipt = ItemReceipt(target: target, trash: false, detail: detail.isEmpty ? "No files" : ListFormatter.localizedString(byJoining: detail))
    }

    func presentTrash(_ recovery: TrashRecovery) {
        if recovery.returnToItem {
            invalidateItemFocus()
            selectedSidebar = recovery.remainingScope
            expandDestination(libraryID: recovery.target.id.libraryID, directory: recovery.target.id.directoryPath)
            itemFeedback.focusRequest = recovery.parentTarget
        }
        itemFeedback.recovery = recovery
        itemFeedback.receipt = ItemReceipt(
            target: recovery.target,
            trash: true,
            detail: "Undo brings back only the last item you moved to Trash. You may lose review history. Undo is available until you quit."
        )
    }

    func hasTrashUndo(for receipt: ItemReceipt) -> Bool {
        guard receipt.trash else { return false }
        let id = receipt.target.id
        return lastTrashedItem?.libraryID == id.libraryID && lastTrashedItem?.source == id.relativePath
    }

    func receiptActionReady(_ receipt: ItemReceipt) -> Bool {
        let id = receipt.target.id
        guard !organizingItem, creation == nil, pendingItemScans[id.libraryID] == nil,
              applyingItemScans[id.libraryID, default: 0] == 0, !offlineLibraryIDs.contains(id.libraryID) else { return false }
        if receipt.trash { return hasTrashUndo(for: receipt) }
        guard let snapshot = latestSnapshotsByLibrary[id.libraryID] else { return false }
        return receipt.target.folder ? snapshot.folders.contains(id.relativePath) : snapshot.documents[id] != nil
    }

    func takeReceiptAnnouncement(_ id: UUID) -> String? {
        guard let receipt = itemFeedback.receipt, receiptActionReady(receipt) else { return nil }
        return itemFeedback.consumeAnnouncement(id)
    }

    var ownsTrashUndo: Bool {
        guard let window = itemReaderWindow, window.isKeyWindow, window.attachedSheet == nil,
              !(window.firstResponder is NSText) else { return false }
        return canUndoFromParent
    }

    var canUndoFromParent: Bool {
        guard let recovery = itemFeedback.recovery, itemFeedback.receipt?.trash == true, lastTrashedItem != nil,
              recovery.returnToItem, focusedLibraryItem == recovery.parentTarget, selectedSidebar == recovery.remainingScope,
              pendingItemScans[recovery.target.id.libraryID] == nil, applyingItemScans[recovery.target.id.libraryID, default: 0] == 0,
              !offlineLibraryIDs.contains(recovery.target.id.libraryID),
              middlePane == .documents, creation == nil, !organizingItem else { return false }
        return true
    }

    func finishItemFeedback(_ id: UUID) {
        guard applyingItemScans[id, default: 0] == 0, pendingItemScans[id] == nil,
              let snapshot = latestSnapshotsByLibrary[id] else { return }
        func presentOnDisk(_ target: LibraryTarget) -> Bool {
            target.folder ? snapshot.folders.contains(target.id.relativePath) : snapshot.documents[target.id] != nil
        }
        if let target = itemFeedback.pendingHighlight, target.id.libraryID == id, presentOnDisk(target) {
            itemFeedback.pendingHighlight = nil
            flash(target)
        }
        if let folder = itemFeedback.pendingFolderSelection, folder.libraryID == id, snapshot.folders.contains(folder.relativePath) {
            itemFeedback.pendingFolderSelection = nil
            if selectedSidebar == .folder(libraryID: id, relativePath: folder.relativePath),
               middlePane == .documents, noteDrafts.active == nil, creation == nil, focusedLibraryItem == nil,
               !itemFeedback.filterFocused, !(itemReaderWindow?.firstResponder is NSText) {
                focusItem(LibraryTarget(id: folder, folder: true))
            }
        }
        guard let recovery = itemFeedback.pendingRestore, recovery.target.id.libraryID == id,
              presentOnDisk(recovery.target) else { return }
        itemFeedback.pendingRestore = nil
        guard noteDrafts.active == nil, recovery.returnToItem, selectedSidebar == recovery.remainingScope, middlePane == .documents,
              currentDocumentID == recovery.reader, listFilterQuery == recovery.filter, !hasPendingReaderOpen,
              creation == nil, focusedLibraryItem == nil || focusedLibraryItem == recovery.parentTarget else { return }
        selectedSidebar = recovery.originalScope
        let restored: LibraryTarget
        if recovery.target.folder, case .folder(id, let path) = recovery.originalScope,
           path == recovery.target.id.relativePath || snapshot.folders.contains(path) && path.hasPrefix(recovery.target.id.relativePath + "/") {
            restored = LibraryTarget(id: DocumentID(libraryID: id, relativePath: path), folder: true)
        } else { restored = recovery.target }
        focusItem(restored)
        if let open = recovery.open, snapshot.documents[open] != nil {
            openDocument(open, keepMiddlePane: true, userInitiated: false)
        }
    }

    func revealItem(_ target: LibraryTarget) {
        itemFeedback.pendingAnnouncement = nil
        noteDrafts.park()
        let id = target.id
        middlePane = .documents
        listFilterQuery = ""
        selectedSidebar = target.directory.isEmpty ? .library(id.libraryID) : .folder(libraryID: id.libraryID, relativePath: target.directory)
        focusItem(target)
    }

    private func focusItem(_ target: LibraryTarget) {
        let id = target.id
        expandDestination(libraryID: id.libraryID, directory: id.directoryPath)
        if !target.folder { documentsCursor = id }
        itemFeedback.focusRequest = target
        flash(target)
        scheduleSave()
    }

    private func flash(_ target: LibraryTarget) {
        itemFeedback.flashTask?.cancel()
        itemFeedback.highlight = target
        itemFeedback.flashTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.itemFeedback.highlight = nil
        }
    }
}

struct ItemReceiptView: View {
    @Environment(\.appearsActive) private var appearsActive
    let store: AppStore
    let receipt: ItemReceipt

    var body: some View {
        let id = receipt.target.id
        let ready = store.receiptActionReady(receipt)
        let announce = appearsActive && ready && store.itemFeedback.pendingAnnouncement == receipt.id
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                Text(receipt.title).font(.headline).lineLimit(2).truncationMode(.middle)
                Spacer()
                Button { store.itemFeedback.receipt = nil } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel("Dismiss")
            }
            Text(store.libraryLabel(for: id.libraryID) + " / " + id.relativePath)
                .font(.callout).lineLimit(3).truncationMode(.middle).help(id.relativePath)
            Text(receipt.detail).font(.callout).foregroundStyle(store.activeColors.mutedText.swiftUIColor)
            if receipt.trash {
                if store.hasTrashUndo(for: receipt) {
                    Button("Undo Move to Trash") { store.undoTrash() }.disabled(!ready)
                }
            } else {
                Button("Show in Library") { store.revealItem(receipt.target) }
                    .disabled(!ready)
            }
        }
        .foregroundStyle(store.activeColors.text.swiftUIColor)
        .padding(12)
        .background(store.activeColors.windowBackground.swiftUIColor, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(store.activeColors.border.swiftUIColor))
        .padding(10)
        // Wait for the rescan and let VoiceOver process the new row focus.
        // SwiftUI cancels the delay if the receipt disappears or stops being actionable.
        .task(id: announce ? receipt.id : nil) {
            guard announce else { return }
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard !Task.isCancelled, let app = NSApp, app.isActive, store.itemReaderWindow?.isKeyWindow == true,
                  let message = store.takeReceiptAnnouncement(receipt.id) else { return }
            NSAccessibility.post(element: app, notification: .announcementRequested, userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue
            ])
        }
    }
}
