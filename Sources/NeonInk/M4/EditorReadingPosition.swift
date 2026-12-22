import AppKit
import NeonInkCore
import NeonInkRendering

/// A clip view moves for keyboard navigation, Find and scrollbar drags as well
/// as trackpad gestures. Sample the top line after scrolling settles, or before
/// leaving the document if the last scroll is still pending.
@MainActor
final class EditorReadingPosition {
    private weak var view: MarkdownSourceTextView?
    private var observer: NSObjectProtocol?
    private var pending: Task<Void, Never>?
    private var lastY: CGFloat = 0
    private weak var store: AppStore?

    init(store: AppStore) {
        self.store = store
    }

    isolated deinit {
        pending?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func attach(_ view: MarkdownSourceTextView?) {
        guard self.view !== view else { return }
        pending?.cancel()
        pending = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        self.view = view
        guard let clip = view?.enclosingScrollView?.contentView else { return }
        lastY = clip.bounds.minY
        clip.postsBoundsChangedNotifications = true
        observer = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scrolled() }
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
        pending?.cancel()
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            self?.flush()
        }
    }

    func flush() {
        guard pending != nil else { return }
        pending?.cancel()
        pending = nil
        guard let view, let store, !store.sourceEditor.session.hasActiveConflict,
              let position = MarkdownViewport.capture(in: view) else { return }
        let visible = view.visibleRect
        store.reportEditorReadingPosition(characterOffset: position.offset,
                                          scrollFraction: visible.minY / max(1, view.frame.height - visible.height))
    }

    func reveal(_ selection: EditorSelection) {
        guard let view else { return }
        view.scrollRangeToVisible(selection.nsRange)
    }
}
