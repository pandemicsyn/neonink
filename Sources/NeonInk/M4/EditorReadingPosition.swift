import AppKit
import NeonInkCore
import NeonInkRendering

/// A clip view moves for keyboard navigation, Find and scrollbar drags as well
/// as trackpad gestures. Sample the top line after scrolling settles, or before
/// leaving the document if the last scroll is still pending.
@MainActor
final class EditorReadingPosition {
    private(set) weak var view: MarkdownSourceTextView?
    private var observer: NSObjectProtocol?
    private var liveScrollObserver: NSObjectProtocol?
    private var pending: Task<Void, Never>?
    private var parked: (entry: NavigationEntry, text: String)?
    private var lastY: CGFloat = 0
    private weak var store: AppStore?

    init(store: AppStore) {
        self.store = store
    }

    isolated deinit {
        pending?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let liveScrollObserver { NotificationCenter.default.removeObserver(liveScrollObserver) }
    }

    func parkForWhatsNew(_ entry: NavigationEntry) {
        guard let store, entry.editorViewport != nil else { return }
        parked = (entry, store.sourceEditor.text)
    }

    func cancelParkedPosition() {
        parked = nil
    }

    func attach(_ view: MarkdownSourceTextView?) {
        guard self.view !== view else { return }
        pending?.cancel()
        pending = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let liveScrollObserver { NotificationCenter.default.removeObserver(liveScrollObserver) }
        self.view?.pendingPositionRestore = nil
        self.view?.onResearchSelection = nil
        self.view = view
        view?.onResearchSelection = { [weak store] in store?.researchSelection() }
        guard let scroll = view?.enclosingScrollView else { return }
        let clip = scroll.contentView
        lastY = clip.bounds.minY
        let returning = parked
        parked = nil
        if let entry = store?.navigationDestination, entry.mode != .read {
            store?.navigationDestination = nil
            if entry.viewport != nil || entry.selection != nil || entry.anchor != nil || entry.linkHeading != nil || entry.backlink != nil {
                restore(entry)
            } else {
                restoreSavedLine()
            }
        } else if let returning, let store, returning.entry.mode == store.sourceEditor.mode,
                  returning.text == store.sourceEditor.text, returning.entry.selection == store.sourceEditor.selection.nsRange {
            restore(returning.entry)
        } else {
            restoreSavedLine()
        }
        clip.postsBoundsChangedNotifications = true
        observer = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scrolled() }
        }
        liveScrollObserver = NotificationCenter.default.addObserver(forName: NSScrollView.didLiveScrollNotification, object: scroll, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didInteract() }
        }
    }

    /// Bringing the insertion point into view can put it near the middle of
    /// the window. Reapply the saved margin after the initial layout, or the
    /// next scroll sample moves the bookmark backwards on every launch.
    private func restoreSavedLine() {
        guard let store, let view, let id = store.currentDocumentID else { return }
        let anchor = store.currentLiveAnchor
        guard anchor.coordinateSpace == .editor, let viewport = anchor.viewport, anchor.characterOffset > 0 else { return }
        let mode = store.sourceEditor.mode
        view.pendingPositionRestore = { [weak self, weak view] in
            guard let self, let view, self.view === view, let store = self.store,
                  store.currentDocumentID == id, store.currentLiveAnchor == anchor, store.sourceEditor.mode == mode,
                  store.sourceEditor.session.documentID == id, !store.sourceEditor.session.hasUnsavedChanges,
                  store.sourceEditor.session.baseRevision == viewport.revision, view.textStorage?.length == viewport.length,
                  view.selectedRange() == NSRange(location: anchor.characterOffset, length: 0) else { return }
            MarkdownViewport(offset: anchor.characterOffset, y: viewport.lineY).restore(in: view)
        }
        view.needsLayout = true
    }

    func offsetIfCaretIsOffscreen() -> Int? {
        guard let view, let content = view.textContentStorage, let layout = view.textLayoutManager,
              let caret = content.location(content.documentRange.location, offsetBy: view.selectedRange().location) else { return nil }
        let visible = view.visibleRect.offsetBy(dx: -view.textContainerOrigin.x, dy: -view.textContainerOrigin.y)
        var onScreen = false
        layout.enumerateTextSegments(in: NSTextRange(location: caret), type: .standard) { _, rect, _, _ in
            onScreen = rect.maxY > visible.minY && rect.minY < visible.maxY
            return false
        }
        return onScreen ? nil : MarkdownViewport.capture(in: view)?.offset
    }

    func restore(_ entry: NavigationEntry) {
        view?.folding?.endArrival()
        guard let viewport = entry.viewport, let view else { return }
        let selection = store?.sourceEditor.selection
        let text = store?.sourceEditor.text
        DispatchQueue.main.async { [weak self, weak view] in
            guard let self, let view, self.view === view, let store,
                  entry.documentID == store.currentDocumentID, entry.revision == store.currentDocumentRevision,
                  selection == store.sourceEditor.selection, text == store.sourceEditor.text else { return }
            if let position = entry.editorViewport {
                position.restore(in: view)
            } else if viewport.width == view.visibleRect.width {
                view.scroll(viewport.origin)
            } else if let anchor = entry.anchor {
                let offset = min(anchor.characterOffset, view.string.utf16.count)
                view.scrollRangeToVisible(NSRange(location: max(0, offset), length: 0))
            }
        }
    }

    func detach(_ view: MarkdownSourceTextView?) {
        guard self.view === view else { return }
        flush()
        attach(nil)
    }

    private func scrolled() {
        guard let clip = view?.enclosingScrollView?.contentView, clip.bounds.minY != lastY else { return }
        lastY = clip.bounds.minY
        if let event = NSApp.currentEvent, event.window === view?.window,
           [.keyDown, .scrollWheel, .leftMouseDragged].contains(event.type) {
            didInteract()
        }
        scheduleSample()
    }

    /// A save can change the revision without moving the clip view. Refresh
    /// an existing position after layout so it still matches on relaunch.
    func didSave(_ id: DocumentID, revision: String) {
        guard let store, view != nil, pending == nil, store.currentDocumentID == id,
              store.sourceEditor.session.documentID == id, store.sourceEditor.session.baseRevision == revision,
              store.currentLiveAnchor.coordinateSpace == .editor, store.currentLiveAnchor.characterOffset > 0,
              store.currentLiveAnchor.viewport?.revision != revision else { return }
        scheduleSample()
    }

    private func scheduleSample() {
        pending?.cancel()
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            self?.flush()
        }
    }

    private func didInteract() {
        view?.pendingPositionRestore = nil
        guard let store, store.sourceEditor.isEditing, !store.isPresentingWhatsNew,
              store.currentDocumentID == store.displayedReadingDocument, store.loadedDocument != nil else { return }
        store.readingPositionUnresolved = false
    }

    func flush() {
        guard pending != nil else { return }
        pending?.cancel()
        pending = nil
        guard let view, view.pendingPositionRestore == nil, let store, !store.sourceEditor.session.hasActiveConflict,
              let position = MarkdownViewport.capture(in: view) else { return }
        let visible = view.visibleRect
        store.reportEditorReadingPosition(characterOffset: position.offset,
                                          scrollFraction: visible.minY / max(1, view.frame.height - visible.height),
                                          lineY: position.y)
    }

    func reveal(_ selection: EditorSelection) {
        guard let view else { return }
        view.scrollRangeToVisible(selection.nsRange)
    }
}
