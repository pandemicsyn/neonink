import AppKit
import NeonInkCore
import NeonInkRendering

/// Preserve unchanged text on either side of a replacement in LF-normalized
/// source. Computing this is reserved for a clean reload, never a keystroke.
@MainActor
struct EditorSourceChange {
    private let old: NSString
    private let new: NSString
    private let prefix: Int
    private let oldEnd: Int
    private let newEnd: Int

    init(from previous: String, to updated: String) {
        old = previous as NSString
        new = updated as NSString
        let change = MarkdownSourceTextView.minimalUTF16Replacement(from: previous, to: updated)
        prefix = change.range.location
        oldEnd = NSMaxRange(change.range)
        newEnd = prefix + change.replacement.utf16.count
    }

    func offset(_ original: Int, trailing: Bool = false) -> Int {
        let position = max(0, min(original, old.length))
        if position < prefix || (trailing && position == prefix) { return position }
        if position >= oldEnd { return newEnd + position - oldEnd }

        // Several disjoint edits can leave the paragraph in between unchanged.
        let line = old.paragraphRange(for: NSRange(location: position, length: 0))
        let projected = min(position, newEnd)
        if line.length > 1 {
            let snippet = old.substring(with: line)
            let match = Self.nearest(snippet, in: new, to: max(0, projected - (position - line.location)))
            if let match { return match + position - line.location }
        }
        return projected
    }

    func remap(_ selection: EditorSelection) -> EditorSelection {
        let start = offset(selection.location)
        let end = selection.isEmpty ? start : offset(selection.endLocation, trailing: true)
        var range = NSRange(location: start, length: max(0, end - start))
        // An insertion beginning with the same characters as the selection
        // can make the common prefix end partway through that selection.
        if !selection.isEmpty, selection.endLocation <= old.length, range.length != selection.length,
           let match = Self.nearest(old.substring(with: selection.nsRange), in: new, to: start) {
            range = NSRange(location: match, length: selection.length)
        }
        return EditorSelection(EditorSelection.safeRange(range, in: new))
    }

    static func nearest(_ snippet: String, in text: NSString, to offset: Int) -> Int? {
        guard !snippet.isEmpty else { return nil }
        let point = max(0, min(offset, text.length))
        let after = text.range(of: snippet, options: .literal, range: NSRange(location: point, length: text.length - point))
        if after.location == point { return point }
        let before = text.range(of: snippet, options: [.backwards, .literal],
                                range: NSRange(location: 0, length: min(text.length, point + snippet.utf16.count)))
        if before.location == NSNotFound { return after.location == NSNotFound ? nil : after.location }
        if after.location == NSNotFound || point - before.location <= after.location - point { return before.location }
        return after.location
    }
}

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
