import AppKit

@MainActor
final class PreviewTextView: NSTextView {
    var handleClick: ((NSPoint) -> Bool)?

    func glyphRect(at offset: Int) -> NSRect {
        let storage = textContentStorage!
        let start = storage.location(storage.documentRange.location, offsetBy: offset)!
        let end = storage.location(start, offsetBy: 1)!
        var frame = NSRect.zero
        textLayoutManager!.enumerateTextSegments(in: NSTextRange(location: start, end: end)!, type: .standard) { _, rect, _, _ in
            frame = rect.offsetBy(dx: self.textContainerOrigin.x, dy: self.textContainerOrigin.y)
            return false
        }
        return frame
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 1, event.modifierFlags.intersection([.shift, .command, .option]).isEmpty,
           handleClick?(convert(event.locationInWindow, from: nil)) == true { return }
        super.mouseDown(with: event)
    }
}

/// A plain-text editor. Only the paragraphs requested by TextKit get a display copy.
@MainActor
final class Editor: NSObject, NSTextViewDelegate, @MainActor NSTextContentStorageDelegate {
    let scroll = NSScrollView()
    let view = PreviewTextView(usingTextLayoutManager: true)
    let media: PreviewMedia
    private let task = try! NSRegularExpression(pattern: #"^[-*+] \[([ xX]?)\](?=\s|$)"#)
    private var active = 0
    private lazy var markup = try! NSRegularExpression(
        pattern: #"^(#{1,6} |[-*+] )|`([^`\r\n]+)`|\*\*([^*\r\n]+)\*\*|\*([^*\r\n]+)\*|\[([^\[\]\r\n]+)\]\([^()\r\n]+\)"#
    )

    init(_ window: NSWindow, source: String, preview: Bool, document: URL = sampleURL) {
        media = PreviewMedia(document: document)
        super.init()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = false
        window.contentView = scroll
        view.frame = scroll.bounds
        view.autoresizingMask = [.width]
        view.isVerticallyResizable = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.textContainerInset = NSSize(width: 40, height: 24)
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticTextCompletionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.smartInsertDeleteEnabled = false
        view.font = .systemFont(ofSize: 17)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 4
        view.defaultParagraphStyle = style
        if preview {
            media.index(source as NSString)
            view.textContentStorage?.delegate = self
        }
        media.onReady = { [weak self] in
            guard let self, view.textContentStorage?.delegate != nil else { return }
            refresh(NSRange(location: 0, length: view.textStorage!.length))
        }
        view.handleClick = { [weak self] point in self?.click(point) ?? false }
        view.string = source
        if preview { view.textStorage?.delegate = media }
        view.delegate = self
        scroll.documentView = view
        window.makeFirstResponder(view)
    }

    func setPreview(_ enabled: Bool) {
        if enabled { media.index(view.textStorage!.mutableString) }
        view.textStorage?.delegate = enabled ? media : nil
        view.textContentStorage?.delegate = enabled ? self : nil
        active = view.selectedRange().location
        refresh(NSRange(location: 0, length: view.textStorage!.length))
        view.scrollRangeToVisible(view.selectedRange())
    }

    /// TextKit caches display paragraphs. Invalidating layout alone reuses stale syntax.
    private func refresh(_ range: NSRange) {
        view.textContentStorage!.performEditingTransaction {
            view.textStorage!.edited(.editedAttributes, range: range, changeInLength: 0)
        }
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard let content = view.textContentStorage, content.delegate != nil,
              let source = view.textStorage?.mutableString else { return }
        let next = view.selectedRange().location
        let previous = min(active, source.length)
        active = next
        let old = source.paragraphRange(for: NSRange(location: previous, length: 0))
        if NSLocationInRange(next, old) { return }
        let new = source.paragraphRange(for: NSRange(location: next, length: 0))
        guard new != old else { return }
        let oldBlock = media.block(at: previous)
        let newBlock = media.block(at: next)
        if oldBlock != newBlock {
            if let oldBlock { refresh(oldBlock) }
            if let newBlock { refresh(newBlock) }
        }
        // Crossing an unformatted line should require no extra layout.
        for line in [old, new] where line.length > 1 {
            let local = NSRange(location: 0, length: line.length)
            let value = source.substring(with: line)
            if value.hasPrefix("![") || markup.firstMatch(in: value, range: local) != nil {
                refresh(line)
            }
        }
    }

    private func click(_ point: NSPoint) -> Bool {
        guard view.textContentStorage?.delegate != nil, !view.hasMarkedText() else { return false }
        let text = view.textStorage!.mutableString
        let offset = view.characterIndexForInsertion(at: point)
        guard offset <= text.length else { return false }
        let range = text.paragraphRange(for: NSRange(location: offset, length: 0))
        let line = text.substring(with: range)
        if line.hasPrefix("![") || media.block(at: range.location) != nil {
            let block = media.block(at: range.location) ?? range
            guard !NSLocationInRange(active, block) else { return false }
            let target = block == range ? range.location + 2 : NSMaxRange(text.paragraphRange(for: NSRange(location: block.location, length: 0)))
            view.setSelectedRange(NSRange(location: target, length: 0))
            return true
        }
        guard let box = task.firstMatch(in: line, range: NSRange(location: 0, length: range.length)) else { return false }
        let glyph = view.glyphRect(at: range.location)
        guard glyph.insetBy(dx: -3, dy: -2).contains(point) else { return false }
        let state = box.range(at: 1)
        let checked = (line as NSString).substring(with: state).lowercased() == "x"
        let replacement = NSRange(location: range.location + state.location, length: state.length)
        view.breakUndoCoalescing()
        view.insertText(checked ? " " : "x", replacementRange: replacement)
        view.breakUndoCoalescing()
        return true
    }

    func textContentStorage(_ content: NSTextContentStorage, textParagraphWith range: NSRange) -> NSTextParagraph? {
        guard range.length > 0, let storage = content.textStorage else { return nil }
        let line = storage.mutableString.substring(with: range)
        if line.hasPrefix("![") || media.block(at: range.location) != nil {
            return media.paragraph(line, range: range, storage: storage, active: active,
                                   dark: view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        }
        guard range.length > 1 else { return nil }
        let matches = markup.matches(in: line, range: NSRange(location: 0, length: range.length))
        guard !matches.isEmpty else { return nil }
        let display = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: range))
        let reveal = NSLocationInRange(active, range)
            || (active == storage.length && NSMaxRange(range) == active && !line.hasSuffix("\n") && !line.hasSuffix("\r"))
        func delimiter(_ span: NSRange, bullet: Bool = false) {
            if reveal {
                display.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: span)
            } else {
                // Keep UTF-16 locations identical to source, including non-ASCII link destinations.
                display.replaceCharacters(in: span, with: bullet ? "• " : String(repeating: "\u{2060}", count: span.length))
            }
        }
        for match in matches {
            let whole = match.range
            if match.range(at: 1).location != NSNotFound {
                if let box = task.firstMatch(in: line, range: NSRange(location: 0, length: range.length)) {
                    let checked = (line as NSString).substring(with: box.range(at: 1)).lowercased() == "x"
                    let glyph = (checked ? "☑" : "☐") + String(repeating: "\u{2060}", count: box.range.length - 1)
                    display.replaceCharacters(in: box.range, with: glyph)
                    display.addAttributes([.font: NSFont.systemFont(ofSize: 20),
                                           .foregroundColor: checked ? NSColor.controlAccentColor : NSColor.secondaryLabelColor],
                                          range: NSRange(location: 0, length: 1))
                    continue
                }
                let heading = line.hasPrefix("#")
                if heading {
                    let size: CGFloat = whole.length == 2 ? 32 : whole.length == 3 ? 25 : 20
                    display.addAttribute(.font, value: NSFont.systemFont(ofSize: size, weight: .bold),
                                         range: NSRange(location: 0, length: range.length))
                }
                delimiter(whole, bullet: !heading)
                continue
            }
            let group = (2...5).first { match.range(at: $0).location != NSNotFound }!
            let body = match.range(at: group)
            switch group {
            case 2:
                display.addAttributes([.font: NSFont.monospacedSystemFont(ofSize: 15, weight: .regular),
                                       .backgroundColor: NSColor.quaternaryLabelColor], range: body)
            case 3:
                display.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: 17), range: body)
            case 4:
                display.addAttribute(.font, value: NSFontManager.shared.convert(.systemFont(ofSize: 17),
                                                                                toHaveTrait: .italicFontMask), range: body)
            default:
                display.addAttribute(.foregroundColor, value: NSColor.linkColor, range: body)
            }
            delimiter(NSRange(location: whole.location, length: body.location - whole.location))
            delimiter(NSRange(location: NSMaxRange(body), length: NSMaxRange(whole) - NSMaxRange(body)))
        }
        return NSTextParagraph(attributedString: display)
    }
}
