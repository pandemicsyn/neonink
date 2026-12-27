import AppKit
import NeonInkCore
import NeonInkRendering

/// Marks the heading someone just followed. A folded destination also gets
/// a button beside it, so the saved fold stays closed until they choose to open it.
@MainActor
final class SectionArrivalCue {
    static let highlightDuration: Duration = .milliseconds(2400)
    /// Room to add below a heading when its last line has no space for the button.
    static let reservedHeight = ShowSectionButton.height + 6

    struct Heading {
        /// Drawn lines in the text view’s coordinates.
        let lines: [NSRect]
        let column: ClosedRange<CGFloat>
        let rtl: Bool
        let title: String
    }

    /// A box centered on the capitals. The full line also has its extra spacing.
    static func box(baseline: CGFloat, font: NSFont, x: ClosedRange<CGFloat>) -> NSRect {
        let margin = 3 - font.descender
        return NSRect(x: x.lowerBound, y: baseline - font.capHeight - margin, width: x.upperBound - x.lowerBound, height: font.capHeight + 2 * margin)
    }

    let button = ShowSectionButton()
    private let highlight = ArrivalHighlightView()
    /// The heading can give up any space it kept for the button.
    var onDismiss: (() -> Void)?
    private weak var view: NSTextView?
    private var fade: Task<Void, Never>?
    private var highlighted = true
    /// Once opened by any control, folding the section again is a new choice.
    private(set) var offersSection = true

    init(in view: NSTextView) {
        self.view = view
        button.onDismiss = { [weak self] in
            self?.withdrawButton()
            self?.onDismiss?()
        }
        fade = Task { [weak self] in
            do { try await Task.sleep(for: Self.highlightDuration) } catch { return }
            self?.endHighlight()
        }
    }

    isolated deinit { fade?.cancel() }

    var isHighlighted: Bool { highlight.superview != nil }

    /// Returns nil when the button needs a line of its own.
    static func buttonFrame(for heading: Heading, size: NSSize) -> NSRect? {
        guard let line = heading.lines.last else { return nil }
        let y = round(line.midY - size.height / 2)
        if heading.rtl {
            let x = line.minX - 10 - size.width
            if x >= heading.column.lowerBound { return NSRect(origin: NSPoint(x: x, y: y), size: size) }
        }
        // Leave the disclosure arrow clear when it sits on this side.
        let x = line.maxX + (heading.rtl ? 32 : 10)
        guard x + size.width <= heading.column.upperBound else { return nil }
        return NSRect(origin: NSPoint(x: x, y: y), size: size)
    }

    static func needsReservedSpace(for heading: Heading) -> Bool {
        buttonFrame(for: heading, size: ShowSectionButton.size) == nil
    }

    func update(_ heading: Heading, isFolded: Bool, colors: ThemePaletteColors?, open: @escaping () -> Void) {
        guard let view, let last = heading.lines.last else { return }
        if highlighted {
            highlight.color = colors?.accent.nsColor ?? .controlAccentColor
            let frame = heading.lines.dropFirst().reduce(heading.lines[0]) { $0.union($1) }.insetBy(dx: -4, dy: 0)
            if highlight.frame != frame { highlight.frame = frame }
            if highlight.superview == nil { view.addSubview(highlight) }
        }
        guard isFolded, offersSection else {
            withdrawButton()
            return
        }
        button.configure(title: heading.title, tint: colors?.accent.nsColor ?? .controlAccentColor)
        button.onPress = open
        let size = ShowSectionButton.size
        let frame = Self.buttonFrame(for: heading, size: size)
            ?? NSRect(x: heading.rtl ? last.maxX - size.width : last.minX, y: round(last.maxY + 2), width: size.width, height: size.height)
        if button.frame != frame { button.frame = frame }
        guard button.superview == nil else { return }
        view.addSubview(button)
    }

    /// A link followed from the page leaves the keyboard on its next step.
    /// Never take focus from the editor, the outline or another control.
    func offerNextStep() {
        guard let view, button.superview === view else { return }
        if !view.isEditable, let window = view.window, window.firstResponder === view, window.makeFirstResponder(button) { return }
        AccessibilityNotification.Announcement("\(button.sectionTitle) is folded. Use Show Section to open it.").post()
    }

    private func endHighlight() {
        highlighted = false
        guard highlight.superview != nil else { return }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            highlight.removeFromSuperview()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            highlight.animator().alphaValue = 0
        } completionHandler: { [weak highlight] in
            MainActor.assumeIsolated { highlight?.removeFromSuperview() }
        }
    }

    private func withdrawButton() {
        offersSection = false
        removeButton()
    }

    private func removeButton() {
        guard button.superview != nil else { return }
        if let window = button.window, window.firstResponder === button { window.makeFirstResponder(view) }
        button.removeFromSuperview()
    }

    func remove() {
        fade?.cancel()
        highlighted = false
        highlight.removeFromSuperview()
        withdrawButton()
    }
}

/// Sits above the text at a low opacity and never takes a click.
private final class ArrivalHighlightView: NSView {
    var color = NSColor.controlAccentColor { didSet { needsDisplay = true } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        color.withAlphaComponent(0.22).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
    }
}

final class ShowSectionButton: NSButton {
    static let height: CGFloat = 24
    static let size: NSSize = {
        let title = NSAttributedString(string: "Show Section", attributes: [.font: labelFont])
        return NSSize(width: ceil(title.size().width) + 34, height: height)
    }()

    private static let labelFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    var onPress: (() -> Void)?
    var onDismiss: (() -> Void)?
    private(set) var sectionTitle = ""
    private var tint = NSColor.controlAccentColor

    init() {
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        title = "Show Section"
        font = Self.labelFont
        isBordered = false
        image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .bold))
        imagePosition = .imageTrailing
        imageHugsTitle = true
        target = self
        action = #selector(activate)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(title: String, tint: NSColor) {
        if self.tint != tint || contentTintColor != tint {
            self.tint = tint
            contentTintColor = tint
            needsDisplay = true
        }
        guard sectionTitle != title || toolTip == nil else { return }
        sectionTitle = title
        toolTip = "Show “\(title)”"
        setAccessibilityLabel("Show Section, \(title)")
    }

    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        tint.withAlphaComponent(isHighlighted ? 0.28 : 0.14).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        super.draw(dirtyRect)
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch event.keyCode {
        case 36, 76: if flags.isEmpty { performClick(nil) } else { super.keyDown(with: event) }
        case 53: onDismiss?()
        default: super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled, let onPress else { return false }
        onPress()
        return true
    }

    @objc private func activate() { onPress?() }
}
