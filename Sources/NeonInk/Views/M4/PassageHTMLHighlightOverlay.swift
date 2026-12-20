import AppKit
import WebKit

struct PassageHTMLHighlightRect: Equatable, Sendable {
    let rect: CGRect
    let slot: Int
}

/// Click-through, accessibility-transparent AppKit overlay mounted above `WKWebView`
/// to render private passage highlights while page JavaScript is active.
@MainActor
final class PassageHTMLHighlightOverlayView: NSView {
    private(set) var highlightRects: [PassageHTMLHighlightRect] = []
    private var slotColors: [Int: NSColor] = [:]

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        autoresizingMask = [.width, .height]
        isHidden = true
        setAccessibilityElement(false)
        setAccessibilityChildren([])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func attach(above webView: WKWebView) {
        let host: NSView = webView.superview ?? webView
        let targetFrame = (host === webView) ? webView.bounds : webView.frame
        if superview !== host {
            removeFromSuperview()
            frame = targetFrame
            host.addSubview(self, positioned: .above, relativeTo: host === webView ? nil : webView)
        } else if frame != targetFrame {
            frame = targetFrame
        }
    }

    func update(rects: [PassageHTMLHighlightRect], slotColors: [Int: NSColor]) {
        guard highlightRects != rects || self.slotColors != slotColors else { return }
        highlightRects = rects
        self.slotColors = slotColors
        isHidden = rects.isEmpty
        needsDisplay = true
    }

    func clear() {
        guard !highlightRects.isEmpty || !isHidden else { return }
        highlightRects = []
        isHidden = true
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        for item in highlightRects {
            guard item.rect.intersects(dirtyRect), let color = slotColors[item.slot] else { continue }
            color.setFill()
            NSBezierPath(roundedRect: item.rect, xRadius: 2, yRadius: 2).fill()
        }
    }
}
