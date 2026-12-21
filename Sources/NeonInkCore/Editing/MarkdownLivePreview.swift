import AppKit

/// Both URLs are necessary. A Markdown image can reach a sibling directory inside its library.
public struct LivePreviewDocument: Equatable, Sendable {
    public let fileURL: URL
    public let libraryRoot: URL

    public init(fileURL: URL, libraryRoot: URL) {
        self.fileURL = fileURL
        self.libraryRoot = libraryRoot
    }
}

/// TextKit 2 requests paragraphs on demand. Only the display copies contain hidden
/// syntax or attachments. The editor, pasteboard, undo manager and disk always see Markdown.
@MainActor
public final class MarkdownLivePreview: NSObject, @MainActor NSTextContentStorageDelegate {
    private weak var view: NSTextView?
    private let media: LivePreviewMedia
    private let markup: LivePreviewMarkup
    private var active = NSNotFound

    public var isLoadingMedia: Bool { media.isLoading }
    public var diagramRenderCount: Int { media.renderCount }

    public init(document: LivePreviewDocument, theme: ResolvedThemeSnapshot) {
        media = LivePreviewMedia(document: document.fileURL, libraryRoot: document.libraryRoot,
                                 theme: MermaidThemeStyle(snapshot: theme))
        markup = LivePreviewMarkup(theme: theme)
        super.init()
        media.onReady = { [weak self] range in self?.refresh(range) }
    }

    public static func bodyAttributes(for theme: ResolvedThemeSnapshot) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = theme.typography.lineSpacingMultiple
        paragraph.lineBreakMode = .byWordWrapping
        return [.font: theme.typography.typeface.nsFont(size: theme.typography.fontSize),
                .foregroundColor: theme.colors.text.nsColor, .paragraphStyle: paragraph]
    }

    public func attach(to view: NSTextView) {
        guard let storage = view.textStorage, let content = view.textContentStorage else { return }
        self.view = view
        active = view.window?.firstResponder === view ? view.selectedRange().location : NSNotFound
        media.index(storage.mutableString)
        storage.delegate = media
        content.delegate = self
        refresh(NSRange(location: 0, length: storage.length))
    }

    public func detach() {
        media.detach()
        guard let view else { return }
        if view.textStorage?.delegate === media { view.textStorage?.delegate = nil }
        if view.textContentStorage?.delegate === self {
            view.textContentStorage?.delegate = nil
            refresh(NSRange(location: 0, length: view.textStorage?.length ?? 0))
        }
        self.view = nil
    }

    /// Invalidating layout alone reuses cached NSTextParagraph objects with stale syntax.
    private func refresh(_ range: NSRange) {
        guard range.length > 0, let content = view?.textContentStorage,
              let storage = content.textStorage, NSMaxRange(range) <= storage.length else { return }
        content.performEditingTransaction {
            storage.edited(.editedAttributes, range: range, changeInLength: 0)
        }
    }

    /// Refresh only the paragraphs the caret enters and leaves. Keep a whole
    /// Mermaid fence editable while the selection moves between its lines.
    public func selectionDidChange(focused: Bool = true) {
        guard let view, !view.hasMarkedText(), let source = view.textStorage?.mutableString else { return }
        let next = focused ? view.selectedRange().location : NSNotFound
        guard next != active else { return }
        let previous = active
        active = next
        func paragraph(_ offset: Int) -> NSRange? {
            guard offset != NSNotFound else { return nil }
            return source.paragraphRange(for: NSRange(location: min(offset, source.length), length: 0))
        }
        let old = paragraph(previous)
        if let old, NSLocationInRange(next, old) { return }
        let new = paragraph(next)
        guard new != old else { return }
        let oldBlock = old.flatMap { media.block(at: $0.location) }
        let newBlock = new.flatMap { media.block(at: $0.location) }
        if oldBlock != newBlock {
            if let oldBlock { refresh(oldBlock) }
            if let newBlock { refresh(newBlock) }
        }
        for case let line? in [old, new] where line.length > 1 && line.length <= LivePreviewMarkup.maxLength {
            guard media.block(at: line.location) == nil, !media.isCode(at: line.location) else { continue }
            if markup.hasSyntax(source.substring(with: line)) { refresh(line) }
        }
    }

    public func textContentStorage(_ content: NSTextContentStorage, textParagraphWith range: NSRange) -> NSTextParagraph? {
        guard range.length > 0, let storage = content.textStorage,
              NSMaxRange(range) <= storage.length, range.length <= LivePreviewMarkup.maxLength else { return nil }
        let line = storage.mutableString.substring(with: range)
        if media.block(at: range.location) != nil {
            return media.paragraph(line, range: range, storage: storage, active: active)
        }
        if media.isCode(at: range.location) { return markup.codeParagraph(storage: storage, range: range) }
        if LivePreviewMedia.imagePrefix(in: line) != nil {
            return media.paragraph(line, range: range, storage: storage, active: active)
        }
        let reveal = NSLocationInRange(active, range)
            || (active == storage.length && NSMaxRange(range) == active && line.last?.isNewline != true)
        return markup.paragraph(line, range: range, storage: storage, reveal: reveal)
    }

    /// Returns false for ordinary selection, modified clicks and non-rendered media.
    public func handleClick(at point: NSPoint, openLink: ((String) -> Void)? = nil) -> Bool {
        guard let view, view.isEditable, !view.hasMarkedText(), let text = view.textStorage?.mutableString else { return false }
        let offset = view.characterIndexForInsertion(at: point)
        guard offset <= text.length else { return false }
        let range = text.paragraphRange(for: NSRange(location: offset, length: 0))
        guard range.length > 0, range.length <= LivePreviewMarkup.maxLength else { return false }
        let line = text.substring(with: range)
        guard !media.isCode(at: range.location) else { return false }
        let diagram = media.block(at: range.location)
        if let openLink {
            guard diagram == nil,
                  let href = markup.link(in: line, at: offset - range.location) else { return false }
            openLink(href)
            return true
        }
        let indent = LivePreviewMedia.imagePrefix(in: line)
        if indent != nil || diagram != nil {
            let block = diagram ?? range
            guard !NSLocationInRange(active, block),
                  let content = view.textContentStorage,
                  let start = content.location(content.documentRange.location, offsetBy: block.location),
                  let paragraph = view.textLayoutManager?.textLayoutFragment(for: start)?.textElement as? NSTextParagraph,
                  paragraph.attributedString.string.hasPrefix("\u{fffc}") else { return false }
            let target = block == range ? range.location + (indent ?? 0) + 2 : NSMaxRange(text.paragraphRange(for: NSRange(location: block.location, length: 0)))
            view.window?.makeFirstResponder(view)
            view.setSelectedRange(NSRange(location: target, length: 0))
            return true
        }
        guard let box = markup.task(in: line),
              let glyph = glyphRect(at: range.location + box.marker.location),
              glyph.insetBy(dx: -3, dy: -2).contains(point) else { return false }
        let replacement = NSRange(location: range.location + box.state.location, length: box.state.length)
        view.window?.makeFirstResponder(view)
        view.breakUndoCoalescing()
        view.insertText(box.checked ? " " : "x", replacementRange: replacement)
        // Leave the insertion point at the label, outside the hidden brackets.
        // A compact [] grows by one character when it becomes [x].
        var label = range.location + NSMaxRange(box.marker) + 1 - box.state.length
        while label < text.length, text.character(at: label) == 32 || text.character(at: label) == 9 {
            label += 1
        }
        if label <= text.length { view.setSelectedRange(NSRange(location: label, length: 0)) }
        view.breakUndoCoalescing()
        return true
    }

    /// TextKit 2 coordinates, including the editor's column insets.
    public func glyphRect(at offset: Int) -> NSRect? {
        guard let view, let storage = view.textContentStorage,
              let start = storage.location(storage.documentRange.location, offsetBy: offset),
              let end = storage.location(start, offsetBy: 1), let range = NSTextRange(location: start, end: end) else { return nil }
        var frame: NSRect?
        view.textLayoutManager?.enumerateTextSegments(in: range, type: .standard) { _, rect, _, _ in
            frame = rect.offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
            return false
        }
        return frame
    }
}
