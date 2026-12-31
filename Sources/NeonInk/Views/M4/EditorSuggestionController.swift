import AppKit
import NeonInkCore
import NeonInkKit
import NeonInkRendering
import SwiftUI

extension EnvironmentValues {
    @Entry var suggestionSource: EditorSuggestionSource?
}

/// Where an editor gets suggestions. Nil when the note’s library hasn’t opted in.
struct EditorSuggestionSource {
    var usage: UsageHistory?
    let id: UUID
    let prepare: @MainActor () -> Void
    let suggest: @MainActor (SuggestionRequest) async -> String?
}

/// Asks for a suggestion after a pause in typing and shows it after the insertion point.
/// The note changes only when someone accepts it.
@MainActor
final class EditorSuggestionController: NSObject {
    private struct Shown {
        let text: String
        let caret: Int
        let length: Int
    }

    static let pause: Duration = .seconds(1)

    private weak var view: MarkdownSourceTextView?
    private var source: EditorSuggestionSource
    private let document: String
    private let theme: ResolvedThemeSnapshot
    private let pause: Duration
    private let space: SuggestionSpace
    private(set) var request: Task<Void, Never>?
    /// The caret and length the pending request or visible suggestion belongs to.
    private var anchor: (caret: Int, length: Int)?
    private var generation = 0
    private var shown: Shown?
    private var applying = false
    private(set) var overlay: EditorSuggestionView?
    private var explainedKeys = false

    var text: String? { shown?.text }

    init(view: MarkdownSourceTextView, source: EditorSuggestionSource, document: String, theme: ResolvedThemeSnapshot, pause: Duration = pause) {
        self.view = view
        self.source = source
        self.document = document
        self.theme = theme
        self.pause = pause
        space = SuggestionSpace(in: view)
        super.init()
        space.onLayoutChange = { [weak self] in self?.layoutChanged() }
    }

    static func configure(_ view: MarkdownSourceTextView, source: EditorSuggestionSource?, document: String, theme: ResolvedThemeSnapshot) {
        if let current = view.suggestion, let source, current.source.id == source.id, current.document == document, current.theme == theme {
            // A rename or a new draft name changes what the source checks.
            current.source = source
            return
        }
        view.suggestion?.close()
        view.suggestion = source.map { EditorSuggestionController(view: view, source: $0, document: document, theme: theme) }
    }

    isolated deinit {
        request?.cancel()
        overlay?.removeFromSuperview()
    }

    static func dictation(in view: MarkdownSourceTextView, theme: ResolvedThemeSnapshot) -> EditorSuggestionController {
        let source = EditorSuggestionSource(id: UUID(), prepare: {}, suggest: { _ in nil })
        return EditorSuggestionController(view: view, source: source, document: "", theme: theme)
    }

    func previewDictation(_ text: String, range: NSRange) -> Bool {
        guard let view, let length = view.textStorage?.length, NSMaxRange(range) <= length,
              !text.isEmpty, isVisible(range.location) else { close(); return false }
        show(text, at: range.location, length: length)
        guard let overlay, overlay.frame.maxY <= view.visibleRect.maxY - 76 else { close(); return false }
        if theme.isDarkSurface, overlay.isInline {
            overlay.wantsLayer = true
            overlay.layer?.shadowColor = theme.colors.accent.nsColor.cgColor
            overlay.layer?.shadowOffset = .zero
            overlay.layer?.shadowOpacity = 0.65
            overlay.layer?.shadowRadius = 4
        }
        return true
    }

    private var active: Bool {
        guard let view, let window = view.window, !window.isVisible || window.isKeyWindow else { return false }
        return view.dictationPreview == nil && view.isEditable && !view.hasMarkedText() && view.selectedRanges.count == 1 &&
            view.selectedRange().length == 0 && window.firstResponder === view
    }

    func changed() {
        guard !applying else { return }
        if typedThrough() { return }
        close()
        guard active, let view, let storage = view.textStorage,
              view.undoManager?.isUndoing != true, view.undoManager?.isRedoing != true else { return }
        let caret = view.selectedRange().location
        anchor = (caret, storage.length)
        let revision = generation
        NotificationCenter.default.addObserver(self, selector: #selector(dismiss(_:)), name: NSWindow.didResignKeyNotification, object: view.window)
        source.prepare()
        request = Task { [weak self, pause] in
            do { try await Task.sleep(for: pause) } catch { return }
            guard let request = self?.nextRequest(revision), let suggest = self?.source.suggest,
                  let reply = await suggest(request), !Task.isCancelled else { return }
            self?.present(reply, revision: revision)
        }
    }

    /// Nil when anything moved on during the pause.
    private func nextRequest(_ revision: Int) -> SuggestionRequest? {
        guard canShow(revision), let anchor, let text = view?.textStorage?.mutableString else { return nil }
        return SuggestionRequest(text: text, caret: anchor.caret)
    }

    private func canShow(_ revision: Int) -> Bool {
        guard revision == generation, active, let view, let anchor, view.completion?.isCompleting != true else { return false }
        return view.selectedRange().location == anchor.caret && view.textStorage?.length == anchor.length && isVisible(anchor.caret)
    }

    private func isVisible(_ caret: Int) -> Bool {
        guard let view, let line = line(at: caret) else { return false }
        let y = line.rect.midY + view.textContainerOrigin.y
        return view.visibleRect.minY <= y && y <= view.visibleRect.maxY
    }

    private func present(_ text: String, revision: Int) {
        guard canShow(revision), let anchor else { return }
        request = nil
        show(text, at: anchor.caret, length: anchor.length)
        guard shown != nil else { return }
        source.usage?.record([.shown: 1])
        revealWrappedLines()
        let help = explainedKeys ? "" : " Press Tab to insert or Escape to dismiss."
        explainedKeys = true
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
            .announcement: "AI suggestion. \(text).\(help)",
            .priority: NSAccessibilityPriorityLevel.low.rawValue
        ])
    }

    /// Typing the suggested letters shortens the suggestion without asking again.
    private func typedThrough() -> Bool {
        guard let shown, active, let view, let storage = view.textStorage,
              view.undoManager?.isUndoing != true, view.undoManager?.isRedoing != true else { return false }
        let caret = view.selectedRange().location
        let count = caret - shown.caret
        guard count > 0, storage.length == shown.length + count, count < shown.text.utf16.count else { return false }
        let typed = storage.mutableString.substring(with: NSRange(location: shown.caret, length: count))
        guard shown.text.utf16.starts(with: typed.utf16), let rest = String(shown.text.utf16.dropFirst(count)),
              !rest.allSatisfy(\.isWhitespace) else { return false }
        show(rest, at: caret, length: storage.length)
        return self.shown != nil
    }

    /// AppKit can report the new selection before the edit that caused it.
    func selectionChanged() {
        guard !applying, let anchor, let view, view.textStorage?.length == anchor.length else { return }
        if !active || view.selectedRange().location != anchor.caret { close() }
    }

    @objc private func dismiss(_ notification: Notification) { close() }

    func close() {
        generation &+= 1
        request?.cancel()
        request = nil
        anchor = nil
        NotificationCenter.default.removeObserver(self)
        guard shown != nil || overlay != nil else { return }
        shown = nil
        overlay?.removeFromSuperview()
        overlay = nil
        space.reserve(0, at: 0)
        require(nil)
    }

    func handle(_ command: Selector) -> Bool {
        guard let shown else { return false }
        guard active else { close(); return false }
        switch command {
        case #selector(NSResponder.cancelOperation(_:)): close()
        case #selector(NSResponder.insertTab(_:)): accept(shown)
        default: return false
        }
        return true
    }

    private func accept(_ suggestion: Shown) {
        close()
        guard let view, view.selectedRange().location == suggestion.caret, view.textStorage?.length == suggestion.length else { return }
        let end = suggestion.caret + suggestion.text.utf16.count
        applying = true
        if view.applyUndoableEdit(.init(replacementRange: NSRange(location: suggestion.caret, length: 0), replacementText: suggestion.text,
                                        resultingSelection: NSRange(location: end, length: 0), actionName: "Insert Suggestion")) {
            source.usage?.record([.accepted: 1, .acceptedWords: suggestion.text.usageWords])
        }
        applying = false
        view.scrollRangeToVisible(view.selectedRange())
        // The accepted words may themselves end in a tag or unfinished link.
        // Local lookup can yield no panel and still own the next keystroke.
        guard let storage = view.textStorage,
              case .prose = MarkdownCompletion.input(in: storage.mutableString, caret: view.selectedRange().location) else { return }
        changed()
    }

    // MARK: - Display

    private func show(_ text: String, at caret: Int, length: Int) {
        guard let view else { return }
        anchor = (caret, length)
        shown = Shown(text: text, caret: caret, length: length)
        view.livePreview?.suggestionSpace = space
        let overlay = overlay ?? EditorSuggestionView()
        self.overlay = overlay
        guard place() else { close(); return }
        if overlay.superview == nil {
            view.addSubview(overlay)
            view.postsFrameChangedNotifications = true
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(viewResized(_:)), name: NSView.frameDidChangeNotification, object: view)
            if let clip = view.enclosingScrollView?.contentView {
                clip.postsBoundsChangedNotifications = true
                center.addObserver(self, selector: #selector(scrolled(_:)), name: NSView.boundsDidChangeNotification, object: clip)
            }
        }
    }

    /// Images loading above and room for wrapped lines both change the height of the note.
    @objc private func viewResized(_ notification: Notification) { reposition() }

    /// Folding or a loaded image can move the line in a short note without changing the editor’s height.
    func layoutChanged() {
        guard shown != nil, !placing else { return }
        view?.textLayoutManager?.textViewportLayoutController.layoutViewport()
        reposition()
    }

    func reposition() {
        if shown != nil, !place() { close() }
    }

    /// Tab must never insert a suggestion nobody can see.
    @objc private func scrolled(_ notification: Notification) {
        guard let shown, let overlay, !placing else { return }
        guard isVisible(shown.caret) else { return close() }
        // A bubble can move to the other side of its line.
        if !overlay.isInline { reposition() }
    }

    /// Writing at the bottom of the window would otherwise hide every line but the first.
    private func revealWrappedLines() {
        guard let view, let overlay, overlay.isInline, overlay.frame.maxY > view.visibleRect.maxY,
              overlay.frame.height < view.visibleRect.height / 2 else { return }
        view.scrollToVisible(overlay.frame)
    }

    private var placing = false

    private func place() -> Bool {
        guard !placing else { return true }
        placing = true
        defer { placing = false }
        guard let view, let shown, let overlay, let storage = view.textStorage, let width = view.textContainer?.size.width,
              shown.caret <= storage.length, let line = line(at: shown.caret) else { return false }
        let origin = view.textContainerOrigin
        let paragraph = storage.mutableString.paragraphRange(for: NSRange(location: shown.caret, length: 0))
        let rest = storage.mutableString.substring(with: NSRange(location: shown.caret, length: NSMaxRange(paragraph) - shown.caret))
        let attributes = attributes(at: shown.caret, in: paragraph)
        // Text after the caret has to stay put, and lines with right-to-left text may not end on the right.
        let inline = rest.allSatisfy(\.isWhitespace) && !Self.hasRightToLeft(storage.mutableString.substring(with: paragraph) + shown.text)
        if inline {
            // Inline suggestions begin exactly where the typed words end.
            // Only floating suggestions need an AI label beside the text.
            let afterSpace = shown.caret == paragraph.location || storage.mutableString.substring(with: NSRange(location: shown.caret - 1, length: 1)).allSatisfy(\.isWhitespace)
            overlay.setInline(shown.text, attributes: attributes, color: faint, indent: line.rect.minX, width: width, canWrapFirst: afterSpace)
            space.reserve(max(0, overlay.contentHeight - overlay.firstLineHeight), at: shown.caret)
            // Reserving room can move this line when the note gets longer.
            let line = self.line(at: shown.caret) ?? line
            let frame = NSRect(x: origin.x, y: origin.y + line.baseline - overlay.firstBaseline, width: width, height: overlay.contentHeight)
            // TextKit leaves spacing after the last paragraph out of the height of the note.
            require(NSMaxRange(paragraph) == storage.length && overlay.contentHeight > overlay.firstLineHeight ? frame.maxY + 8 : nil)
            overlay.frame = frame
        } else {
            require(nil)
            space.reserve(0, at: 0)
            overlay.setBubble(shown.text, attributes: attributes, theme: theme, width: min(width, 440), tint: view.dictationPreview === self ? faint : nil)
            let size = overlay.bubbleSize
            let below = line.rect.maxY + origin.y + 3
            let above = line.rect.minY + origin.y - 3 - size.height
            let fitsBelow = below + size.height <= view.visibleRect.maxY || above < view.visibleRect.minY
            let x = min(max(origin.x, line.rect.minX + origin.x - EditorSuggestionView.padding.width), origin.x + max(0, width - size.width))
            overlay.frame = NSRect(origin: NSPoint(x: x, y: fitsBelow ? below : above), size: size)
            let visible = view.visibleRect.insetBy(dx: 0, dy: -2)
            guard visible.minY <= overlay.frame.minY, overlay.frame.maxY <= visible.maxY else { return false }
        }
        overlay.needsDisplay = true
        return true
    }

    /// Extra height for lines past the end of the note. The editor keeps it when the window resizes.
    private(set) var requiredHeight: CGFloat?

    private func require(_ height: CGFloat?) {
        guard height != requiredHeight, let view else { return }
        requiredHeight = height
        view.minSize.height = max(view.enclosingScrollView?.contentSize.height ?? 0, height ?? 0)
        view.sizeToFit()
    }

    /// Container coordinates.
    private func line(at caret: Int) -> (rect: CGRect, baseline: CGFloat)? {
        guard let layout = view?.textLayoutManager, let content = view?.textContentStorage,
              let location = content.location(content.documentRange.location, offsetBy: caret) else { return nil }
        let range = NSTextRange(location: location)
        layout.ensureLayout(for: range)
        var result: (CGRect, CGFloat)?
        layout.enumerateTextSegments(in: range, type: .standard, options: .upstreamAffinity) { _, rect, baseline, _ in
            result = (rect, rect.minY + baseline)
            return false
        }
        return result.map { (rect: $0.0, baseline: $0.1) }
    }

    /// Match what Live Preview draws, such as a heading’s size or a list’s hanging indent.
    private func attributes(at caret: Int, in paragraph: NSRange) -> [NSAttributedString.Key: Any] {
        guard let view else { return [:] }
        var result = view.editorTypingAttributes
        guard paragraph.length > 0, let content = view.textContentStorage,
              let start = content.location(content.documentRange.location, offsetBy: paragraph.location),
              let display = (view.textLayoutManager?.textLayoutFragment(for: start)?.textElement as? NSTextParagraph)?.attributedString,
              display.length > 0 else { return result }
        if let style = display.attribute(.paragraphStyle, at: 0, effectiveRange: nil) { result[.paragraphStyle] = style }
        let body = result[.font] as? NSFont
        let previous = min(display.length, caret - paragraph.location) - 1
        // Hidden Markdown is drawn at almost no size.
        if previous >= 0, let font = display.attribute(.font, at: previous, effectiveRange: nil) as? NSFont, font.pointSize >= (body?.pointSize ?? 0) * 0.7 {
            result[.font] = font
        }
        return result
    }

    private var faint: NSColor {
        if view?.dictationPreview === self { return theme.colors.accent.nsColor }
        let color = theme.colors.mutedText.nsColor
        return NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? color : color.withAlphaComponent(0.7)
    }

    private static func hasRightToLeft(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            switch $0.value {
            case 0x590...0x8FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF: true
            default: false
            }
        }
    }
}

/// Draws a suggestion over the editor. Clicks go through to the text.
final class EditorSuggestionView: NSView {
    static let padding = NSSize(width: 8, height: 5)

    private let content = NSTextContentStorage()
    private let layout = NSTextLayoutManager()
    private let container = NSTextContainer()
    private var bubble: (fill: NSColor, border: NSColor)?
    private(set) var firstBaseline: CGFloat = 0
    private(set) var firstLineHeight: CGFloat = 0
    private(set) var contentHeight: CGFloat = 0
    private var contentWidth: CGFloat = 0

    var isInline: Bool { bubble == nil }
    var bubbleSize: NSSize { NSSize(width: ceil(contentWidth) + 2 * Self.padding.width, height: ceil(contentHeight) + 2 * Self.padding.height) }

    init() {
        super.init(frame: .zero)
        container.lineFragmentPadding = 0
        layout.textContainer = container
        content.addTextLayoutManager(layout)
        setAccessibilityElement(false)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setInline(_ text: String, attributes: [NSAttributedString.Key: Any], color: NSColor, indent: CGFloat, width: CGFloat, canWrapFirst: Bool) {
        bubble = nil
        let style = Self.style(attributes)
        style.baseWritingDirection = .leftToRight
        style.firstLineHeadIndent = min(indent, max(0, width - 1))
        // A zero-width space lets the first word move down whole when it doesn’t fit.
        set((canWrapFirst ? "\u{200B}" : "") + text, attributes, style, color, width)
    }

    func setBubble(_ text: String, attributes: [NSAttributedString.Key: Any], theme: ResolvedThemeSnapshot, width: CGFloat, tint: NSColor? = nil) {
        bubble = (theme.colors.readerBackground.nsColor, theme.colors.border.nsColor)
        let style = Self.style(attributes)
        style.firstLineHeadIndent = 0
        style.headIndent = 0
        // The editor's line spacing goes above each line and would leave the text low in the box.
        style.lineHeightMultiple = 1
        // Dictation uses this bubble too. Label only the generated text, never
        // the dictation preview or the string Tab inserts into the document.
        let label = tint == nil ? NSAttributedString(string: "AI   ", attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold),
            .foregroundColor: theme.colors.text.nsColor, .paragraphStyle: style
        ]) : nil
        set(text.trimmingCharacters(in: .whitespaces), attributes, style, tint ?? theme.colors.mutedText.nsColor,
            max(40, width - 2 * Self.padding.width), label: label)
    }

    private static func style(_ attributes: [NSAttributedString.Key: Any]) -> NSMutableParagraphStyle {
        let style = ((attributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        style.paragraphSpacing = 0
        style.paragraphSpacingBefore = 0
        style.alignment = .left
        return style
    }

    private func set(_ text: String, _ attributes: [NSAttributedString.Key: Any], _ style: NSParagraphStyle, _ color: NSColor, _ width: CGFloat,
                     label: NSAttributedString? = nil) {
        var plain: [NSAttributedString.Key: Any] = [.paragraphStyle: style, .foregroundColor: color]
        plain[.font] = attributes[.font]
        container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        let display = NSMutableAttributedString(string: text, attributes: plain)
        if let label { display.insert(label, at: 0) }
        content.performEditingTransaction { content.textStorage?.setAttributedString(display) }
        layout.ensureLayout(for: layout.documentRange)
        contentHeight = 0
        contentWidth = 0
        firstLineHeight = 0
        var first = true
        layout.enumerateTextSegments(in: layout.documentRange, type: .standard) { _, rect, baseline, _ in
            if first {
                firstBaseline = rect.minY + baseline
                firstLineHeight = rect.maxY
                first = false
            }
            contentHeight = max(contentHeight, rect.maxY)
            contentWidth = max(contentWidth, rect.maxX)
            return true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        var origin = CGPoint.zero
        if let bubble {
            let box = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
            bubble.fill.setFill()
            box.fill()
            bubble.border.setStroke()
            box.stroke()
            origin = CGPoint(x: Self.padding.width, y: Self.padding.height)
        }
        layout.enumerateTextLayoutFragments(from: nil, options: .ensuresLayout) { fragment in
            fragment.draw(at: CGPoint(x: origin.x + fragment.layoutFragmentFrame.minX, y: origin.y + fragment.layoutFragmentFrame.minY), in: context)
            return true
        }
    }
}
