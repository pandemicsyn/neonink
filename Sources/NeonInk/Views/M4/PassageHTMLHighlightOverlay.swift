import AppKit
import NeonInkCore
import NeonInkRendering
import QuartzCore
import WebKit

struct PassageHTMLHighlightRect: Equatable, Sendable {
    let rect: CGRect
    let slot: Int
}

/// Overlay-calibrated fill wash and bottom accent underline for a highlight slot.
/// Keeps text glyphs legible when composited above a `WKWebView` on light or dark pages.
struct PassageHTMLHighlightSlotStyle: Equatable, Sendable {
    static let maxOverlayFillAlpha: Double = 0.28
    static let baseFillAlphaKnee: Double = 0.22

    let fillHex: HexColor
    let fillAlpha: Double
    let underlineHex: HexColor
    let underlineAlpha: Double
    let underlineHeight: CGFloat

    var nsFillColor: NSColor {
        fillHex.nsColor.withAlphaComponent(CGFloat(fillAlpha))
    }

    var nsUnderlineColor: NSColor {
        underlineHex.nsColor.withAlphaComponent(CGFloat(underlineAlpha))
    }

    static func overlayStyle(
        from roleColors: PassageHighlightPalette.RoleColors,
        isEmphasized: Bool
    ) -> PassageHTMLHighlightSlotStyle {
        let rawAlpha = min(max(roleColors.backgroundAlpha, 0), 1)
        let fillAlpha: Double
        if rawAlpha <= baseFillAlphaKnee {
            fillAlpha = rawAlpha
        } else {
            let compressed = baseFillAlphaKnee + (rawAlpha - baseFillAlphaKnee) * 0.14
            fillAlpha = min(maxOverlayFillAlpha, compressed)
        }
        let isStrongRole = isEmphasized || rawAlpha > baseFillAlphaKnee
        let underlineHeight: CGFloat = isStrongRole ? 2.0 : 1.0
        let rawUnderlineAlpha = min(max(roleColors.underlineAlpha, 0), 1)
        let underlineAlpha = min(isStrongRole ? max(rawUnderlineAlpha, 0.70) : rawUnderlineAlpha * 0.75, 0.95)
        return PassageHTMLHighlightSlotStyle(
            fillHex: roleColors.backgroundHex,
            fillAlpha: fillAlpha,
            underlineHex: roleColors.underlineHex,
            underlineAlpha: underlineAlpha,
            underlineHeight: underlineHeight
        )
    }
}

/// Click-through, accessibility-transparent AppKit overlay mounted above `WKWebView`
/// to render private passage highlights while page JavaScript is active.
@MainActor
final class PassageHTMLHighlightOverlayView: NSView {
    private struct SlotLayerPair {
        let fill: CAShapeLayer
        let underline: CAShapeLayer
    }

    private(set) var highlightRects: [PassageHTMLHighlightRect] = []
    private(set) var slotStyles: [Int: PassageHTMLHighlightSlotStyle] = [:]
    private var slotLayers: [Int: SlotLayerPair] = [:]

    var activeSlotLayerSlots: Set<Int> {
        Set(slotLayers.keys)
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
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

    override func layout() {
        super.layout()
        guard !slotLayers.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for pair in slotLayers.values {
            pair.fill.frame = bounds
            pair.underline.frame = bounds
        }
        CATransaction.commit()
    }

    func update(rects: [PassageHTMLHighlightRect], slotStyles: [Int: PassageHTMLHighlightSlotStyle]) {
        guard highlightRects != rects || self.slotStyles != slotStyles else { return }
        highlightRects = rects
        self.slotStyles = slotStyles
        isHidden = rects.isEmpty
        rebuildShapeLayers()
    }

    func clear() {
        guard !highlightRects.isEmpty || !slotLayers.isEmpty || !isHidden else { return }
        highlightRects = []
        isHidden = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for pair in slotLayers.values {
            pair.fill.removeFromSuperlayer()
            pair.underline.removeFromSuperlayer()
        }
        slotLayers.removeAll()
        CATransaction.commit()
    }

    private func rebuildShapeLayers() {
        var groupedRects: [Int: [CGRect]] = [:]
        for item in highlightRects where slotStyles[item.slot] != nil {
            groupedRects[item.slot, default: []].append(item.rect)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        for slot in Array(slotLayers.keys) where groupedRects[slot] == nil {
            if let pair = slotLayers.removeValue(forKey: slot) {
                pair.fill.removeFromSuperlayer()
                pair.underline.removeFromSuperlayer()
            }
        }

        guard !groupedRects.isEmpty, let rootLayer = layer else { return }

        for slot in groupedRects.keys.sorted() {
            guard let rects = groupedRects[slot], !rects.isEmpty, let style = slotStyles[slot] else { continue }
            let pair: SlotLayerPair
            if let existing = slotLayers[slot] {
                pair = existing
            } else {
                let fill = CAShapeLayer()
                fill.fillRule = .nonZero
                fill.strokeColor = nil
                let underline = CAShapeLayer()
                underline.fillRule = .nonZero
                underline.strokeColor = nil
                rootLayer.addSublayer(fill)
                rootLayer.addSublayer(underline)
                pair = SlotLayerPair(fill: fill, underline: underline)
                slotLayers[slot] = pair
            }

            let fillPath = CGMutablePath()
            let underlinePath = CGMutablePath()
            let drawUnderline = style.underlineHeight > 0 && style.underlineAlpha > 0

            for rect in rects {
                let corner = min(2, rect.width * 0.5, rect.height * 0.5)
                if corner >= 0.25 {
                    fillPath.addRoundedRect(in: rect, cornerWidth: corner, cornerHeight: corner)
                } else {
                    fillPath.addRect(rect)
                }
                if drawUnderline {
                    let barHeight = min(style.underlineHeight, rect.height)
                    let barRect = CGRect(
                        x: rect.minX,
                        y: rect.maxY - barHeight,
                        width: rect.width,
                        height: barHeight
                    )
                    underlinePath.addRect(barRect)
                }
            }

            pair.fill.frame = bounds
            pair.fill.fillColor = style.nsFillColor.cgColor
            pair.fill.path = fillPath

            pair.underline.frame = bounds
            pair.underline.fillColor = style.nsUnderlineColor.cgColor
            pair.underline.path = underlinePath.isEmpty ? nil : underlinePath
        }
    }
}
