import AppKit

/// Keep one silhouette and a fixed footprint as the server and update state change.
enum AgentMenuBarIcon: Sendable {
    case drop, dimmed, update, warning

    @MainActor
    var image: NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { @Sendable _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            draw(in: context)
            return true
        }
        image.isTemplate = true
        return image
    }

    private func draw(in context: CGContext) {
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        defer { context.endTransparencyLayer() }
        // The drop from script/app-icons.mjs, optically rounded to the menu bar grid.
        context.setFillColor(gray: 0, alpha: self == .dimmed ? 0.58 : 1)
        context.move(to: CGPoint(x: 9, y: 0.5))
        context.addCurve(to: CGPoint(x: 15, y: 11.5), control1: CGPoint(x: 10.35, y: 3.15), control2: CGPoint(x: 15, y: 7.1))
        context.addArc(center: CGPoint(x: 9, y: 11.5), radius: 6, startAngle: 0, endAngle: .pi, clockwise: false)
        context.addCurve(to: CGPoint(x: 9, y: 0.5), control1: CGPoint(x: 3, y: 7.1), control2: CGPoint(x: 7.65, y: 3.15))
        context.fillPath()

        // Cut the highlight and badge separation out of the mask so they work on any menu bar.
        context.setBlendMode(.clear)
        context.setLineCap(.round)
        context.setLineWidth(1.35)
        context.move(to: CGPoint(x: 5, y: 11.8))
        context.addQuadCurve(to: CGPoint(x: 7.8, y: 15.45), control: CGPoint(x: 5.25, y: 14.5))
        context.strokePath()

        guard self == .update || self == .warning else { return }
        let badge = self == .warning ? CGRect(x: 11, y: 1, width: 7, height: 7) : CGRect(x: 12, y: 1.5, width: 5, height: 5)
        context.fillEllipse(in: badge.insetBy(dx: -1.2, dy: -1.2))
        context.setBlendMode(.normal)
        context.fillEllipse(in: badge)

        if self == .warning {
            context.setBlendMode(.clear)
            context.setLineWidth(1.15)
            context.move(to: CGPoint(x: badge.midX, y: 2.6))
            context.addLine(to: CGPoint(x: badge.midX, y: 4.45))
            context.strokePath()
            context.fillEllipse(in: CGRect(x: badge.midX - 0.7, y: 5.7, width: 1.4, height: 1.4))
        }
    }
}
