import AppKit

/// A position in the underlying Markdown and its vertical distance from the
/// clip origin. The insertion point can be hundreds of paragraphs away.
public struct MarkdownViewport: Equatable {
    public var offset: Int
    package let y: CGFloat

    package init(offset: Int, y: CGFloat) {
        self.offset = offset
        self.y = y
    }

    @MainActor
    public static func capture(in view: NSTextView) -> Self? {
        guard view.enclosingScrollView != nil, !view.visibleRect.isEmpty else { return nil }
        let top = view.visibleRect.minY
        if top <= 0 { return Self(offset: 0, y: 0) }
        let point = NSPoint(x: view.textContainerOrigin.x + 1, y: top + min(24, view.visibleRect.height / 2))
        let offset = view.characterIndexForInsertion(at: point)
        guard offset != NSNotFound, let line = lineY(at: offset, in: view) else { return nil }
        return Self(offset: offset, y: line - top)
    }

    @MainActor
    private static func lineY(at offset: Int, in view: NSTextView) -> CGFloat? {
        guard let content = view.textContentStorage, let layout = view.textLayoutManager,
              let start = content.location(content.documentRange.location, offsetBy: offset) else { return nil }
        var y: CGFloat?
        layout.enumerateTextSegments(in: NSTextRange(location: start), type: .standard) { _, rect, _, _ in
            y = rect.minY + view.textContainerOrigin.y
            return false
        }
        return y
    }

    @MainActor
    public func restore(in view: NSTextView) {
        guard let scroll = view.enclosingScrollView, let storage = view.textStorage else { return }
        let clip = scroll.contentView
        let target = min(offset, storage.length)
        if target == 0, y == 0 || storage.length == 0 {
            if clip.bounds.minY != 0 { view.scroll(.zero) }
            return
        }
        // A non-contiguous TextKit layout may initially estimate the height
        // above the target. Lay out its new viewport before correcting the y.
        view.scrollRangeToVisible(NSRange(location: target, length: 0))
        view.textLayoutManager?.textViewportLayoutController.layoutViewport()
        guard let line = Self.lineY(at: target, in: view) else { return }
        var bounds = clip.bounds
        bounds.origin.y = line - y
        let origin = clip.constrainBoundsRect(bounds).origin
        if abs(origin.y - clip.bounds.minY) > 0.5 {
            clip.scroll(to: origin)
            scroll.reflectScrolledClipView(clip)
        }
    }
}
