import AppKit
import NeonInkCore

/// Both URLs are necessary. A Markdown image can reach a sibling directory inside its library.
public struct LivePreviewDocument: Equatable, Sendable {
    public let fileURL: URL
    public let libraryRoot: URL

    public let wiki: WikiLibrary?
    public init(fileURL: URL, libraryRoot: URL, wiki: WikiLibrary? = nil) {
        self.wiki = wiki
        self.fileURL = fileURL
        self.libraryRoot = libraryRoot
    }
}

/// TextKit 2 requests paragraphs on demand. Only the display copies contain hidden
/// syntax or attachments. The editor, pasteboard, undo manager and disk always see Markdown.
@MainActor
public final class MarkdownLivePreview: NSObject, @MainActor NSTextContentStorageDelegate, @MainActor NSTextStorageDelegate {
    private weak var view: NSTextView?
    private let media: LivePreviewMedia
    private let markup: LivePreviewMarkup
    private let tables: LivePreviewTables
    private let lists = LivePreviewLists()
    private var pendingTableRefresh: NSRange?
    private var active = NSNotFound
    public weak var suggestionSpace: SuggestionSpace?

    package var hasVideos: Bool { media.hasVideos }
    public var isLoadingMedia: Bool { media.isLoading }
    /// Excludes diagrams, which can take long enough that nobody should wait for them.
    public var isLoadingImages: Bool { media.isLoadingImages }
    public var diagramRenderCount: Int { media.renderCount }
    var tableParseCount: Int { tables.parseCount }
    var listParseCount: Int { lists.parseCount }

    public convenience init(document: LivePreviewDocument, theme: ResolvedThemeSnapshot) {
        self.init(document: document, theme: theme, renderer: nil)
    }

    init(document: LivePreviewDocument, theme: ResolvedThemeSnapshot, renderer: (any MermaidSnapshotRendering)?) {
        media = LivePreviewMedia(document: document.fileURL, libraryRoot: document.libraryRoot,
                                 theme: MermaidThemeStyle(snapshot: theme), renderer: renderer)
        media.wikiImages = document.wiki.map { WikiImages($0) }
        markup = LivePreviewMarkup(theme: theme, document: document.wiki?.source.relativePath)
        tables = LivePreviewTables(theme: theme)
        super.init()
        media.onReady = { [weak self] range in self?.refreshMedia(range) }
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
        tables.reset()
        lists.reset()
        selectTable(at: active, in: storage.mutableString)
        storage.delegate = self
        content.delegate = self
        refresh(NSRange(location: 0, length: storage.length))
    }

    public func detach() {
        media.detach()
        tables.reset()
        lists.reset()
        pendingTableRefresh = nil
        guard let view else { return }
        if view.textStorage?.delegate === self { view.textStorage?.delegate = nil }
        if view.textContentStorage?.delegate === self {
            view.textContentStorage?.delegate = nil
            refresh(NSRange(location: 0, length: view.textStorage?.length ?? 0))
        }
        self.view = nil
    }

    public func textStorage(_ storage: NSTextStorage, willProcessEditing mask: NSTextStorageEditActions,
                            range: NSRange, changeInLength delta: Int) {
        guard mask.contains(.editedCharacters) else { return }
        // Joining the empty final line can move the old caret beyond EOF.
        // TextKit requests the joined paragraph before the selection callback.
        if active != NSNotFound, active > storage.length { active = storage.length }
        media.textStorage(storage, willProcessEditing: mask, range: range, changeInLength: delta)
        guard range.location != NSNotFound, NSMaxRange(range) <= storage.length else {
            tables.reset()
            lists.reset()
            return
        }
        let text = storage.mutableString
        let restyled = lists.didEdit(text, range: range, delta: delta, isFenced: isFenced)
        let table = tables.didEdit(text, range: range, delta: delta)
        let affected = restyled.map { NSUnionRange($0, table ?? $0) } ?? table
        if let pending = pendingTableRefresh {
            let start = min(pending.location, range.location)
            let end = min(storage.length, max(NSMaxRange(range), NSMaxRange(pending) + max(delta, 0)))
            let updated = NSRange(location: start, length: end - start)
            pendingTableRefresh = NSUnionRange(updated, affected ?? updated)
        } else if let affected {
            // Don't turn the user's character edit into a larger undo operation.
            pendingTableRefresh = affected
            Task { [weak self, weak storage] in
                guard let self, let pending = self.pendingTableRefresh, storage?.delegate === self else { return }
                self.pendingTableRefresh = nil
                self.refresh(pending)
            }
        }
    }

    private func isFenced(_ offset: Int) -> Bool {
        media.isCode(at: offset) || media.block(at: offset) != nil
    }

    private func listContext(at line: NSRange, in text: NSString) -> LivePreviewLists.Context? {
        lists.context(at: line, in: text, isFenced: isFenced)
    }

    /// Without a list to explain it, four columns of whitespace mean code.
    private func isIndentedCode(_ line: String, context: LivePreviewLists.Context?) -> Bool {
        context == .code || (context == nil && LivePreviewMarkup.isIndentedCode(line) && !line.allSatisfy(\.isWhitespace))
    }

    private func selectTable(at offset: Int, in source: NSString) {
        tables.select(isFenced(offset) ? NSNotFound : offset, in: source)
    }

    /// Invalidating layout alone reuses cached NSTextParagraph objects with stale syntax.
    private func refresh(_ range: NSRange) {
        guard range.length > 0, let content = view?.textContentStorage,
              let storage = content.textStorage, NSMaxRange(range) <= storage.length else { return }
        content.performEditingTransaction {
            storage.edited(.editedAttributes, range: range, changeInLength: 0)
        }
    }

    /// A late image or diagram above the reader can change the height of
    /// everything preceding the viewport without moving the insertion point.
    private func refreshMedia(_ range: NSRange) {
        defer { suggestionSpace?.onLayoutChange?() }
        guard let view, view.visibleRect.minY > 0,
              let position = MarkdownViewport.capture(in: view), position.offset >= NSMaxRange(range) else {
            refresh(range)
            return
        }
        refresh(range)
        ensureLayout(range, in: view)
        position.restore(in: view)
    }

    private func ensureLayout(_ range: NSRange, in view: NSTextView) {
        guard let content = view.textContentStorage,
              let start = content.location(content.documentRange.location, offsetBy: range.location),
              let end = content.location(start, offsetBy: range.length),
              let textRange = NSTextRange(location: start, end: end) else { return }
        view.textLayoutManager?.ensureLayout(for: textRange)
    }

    /// Refresh only the paragraphs the caret enters and leaves. Keep a whole
    /// Mermaid fence or table editable while the selection moves between its lines.
    public func selectionDidChange(focused: Bool = true) {
        guard let view, !view.hasMarkedText(), let source = view.textStorage?.mutableString else { return }
        let next = focused ? view.selectedRange().location : NSNotFound
        guard next != active else { return }
        let previous = active
        active = next
        let oldTable = tables.editing
        selectTable(at: next, in: source)
        let newTable = tables.editing
        if oldTable != newTable {
            let anchor = oldTable.flatMap { table -> CGFloat? in
                guard next != NSNotFound, next >= NSMaxRange(table), newTable == nil,
                      view.selectedRange().length == 0, view.enclosingScrollView != nil,
                      let content = view.textContentStorage,
                      let viewport = view.textLayoutManager?.textViewportLayoutController.viewportRange,
                      next >= content.offset(from: content.documentRange.location, to: viewport.location),
                      next <= content.offset(from: content.documentRange.location, to: viewport.endLocation),
                      let rect = glyphRect(at: next), (view.visibleRect.minY...view.visibleRect.maxY).contains(rect.midY) else { return nil }
                return rect.midY - view.visibleRect.minY
            }
            if let oldTable { refresh(oldTable) }
            if let newTable { refresh(newTable) }
            if let anchor, let oldTable {
                let tail = tables.tailRange(of: oldTable, in: source, viewportHeight: view.visibleRect.height)
                ensureLayout(tail, in: view)
                restoreTableCaret(at: next, viewportY: anchor)
            }
        } else if newTable != nil {
            return
        }
        func paragraph(_ offset: Int) -> NSRange? {
            guard offset != NSNotFound else { return nil }
            return source.paragraphRange(for: NSRange(location: min(offset, source.length), length: 0))
        }
        let old = paragraph(previous)
        let new = paragraph(next)
        if let old, old == new, old.length > 0 {
            // Keep tasks clickable while editing their label. Reveal their
            // brackets only when the insertion point enters the marker.
            if old.length <= LivePreviewMarkup.maxLength,
               [9, 32, 42, 43, 45].contains(source.character(at: old.location)),
               let box = markup.task(in: source.substring(with: old), context: listContext(at: old, in: source)),
               box.containsBracketOffset(previous - old.location) != box.containsBracketOffset(next - old.location) {
                refresh(old)
            }
            return
        }
        guard new != old else { return }
        let oldBlock = old.flatMap { media.block(at: $0.location) }
        let newBlock = new.flatMap { media.block(at: $0.location) }
        if oldBlock != newBlock {
            if let oldBlock { refresh(oldBlock) }
            if let newBlock { refresh(newBlock) }
        }
        for case let line? in [old, new] where line.length > 1 && line.length <= LivePreviewMarkup.maxLength {
            if let oldTable, NSLocationInRange(line.location, oldTable) { continue }
            if let newTable, NSLocationInRange(line.location, newTable) { continue }
            guard media.block(at: line.location) == nil, !media.isCode(at: line.location) else { continue }
            if markup.hasSyntax(source.substring(with: line), context: listContext(at: line, in: source)) { refresh(line) }
        }
    }

    /// A tall grid can be much higher than its source. TextKit may anchor a
    /// viewport inside that attachment to its first line when it reflows.
    private func restoreTableCaret(at offset: Int, viewportY: CGFloat) {
        guard let view, let scroll = view.enclosingScrollView else { return }
        view.textLayoutManager?.textViewportLayoutController.layoutViewport()
        view.scrollRangeToVisible(view.selectedRange())
        guard let caret = glyphRect(at: offset) else { return }
        let clip = scroll.contentView
        var bounds = clip.bounds
        let target = caret.midY - viewportY
        guard abs(bounds.minY - target) > caret.height else { return }
        bounds.origin.y = target
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(clip)
    }

    public func textContentStorage(_ content: NSTextContentStorage, textParagraphWith range: NSRange) -> NSTextParagraph? {
        guard range.length > 0, let storage = content.textStorage, NSMaxRange(range) <= storage.length else { return nil }
        let paragraph = displayParagraph(storage, range: range)
        guard let suggestionSpace else { return paragraph }
        return suggestionSpace.paragraph(paragraph, range: range, storage: storage)
    }

    private func displayParagraph(_ storage: NSTextStorage, range: NSRange) -> NSTextParagraph? {
        if let block = media.block(at: range.location) {
            guard block.length <= LivePreviewMedia.maxMermaidSourceBytes else { return nil }
            return media.paragraph(storage.mutableString.substring(with: range), range: range, storage: storage, active: active)
        }
        if range.length > LivePreviewMarkup.maxLength {
            // Keep the general inline markup guard for large paragraphs. A long
            // table row must still participate in its block's presentation.
            let text = storage.mutableString
            guard !media.isCode(at: range.location),
                  text.range(of: "|", options: .literal, range: range).location != NSNotFound else { return nil }
            return tables.paragraph(text.substring(with: range), range: range, text: text, container: view?.textContainer)
        }
        let line = storage.mutableString.substring(with: range)
        if media.isCode(at: range.location) {
            return markup.codeParagraph(storage: storage, range: range, language: media.codeLanguage(at: range.location))
        }
        if let table = tables.paragraph(line, range: range, text: storage.mutableString, container: view?.textContainer) { return table }
        let context = listContext(at: range, in: storage.mutableString)
        if isIndentedCode(line, context: context) {
            return markup.codeParagraph(storage: storage, range: range)
        }
        if LivePreviewMedia.imagePrefix(in: line) != nil, let preview = media.paragraph(line, range: range, storage: storage, active: active) {
            return preview
        }
        let reveal = NSLocationInRange(active, range)
            || (active == storage.length && NSMaxRange(range) == active && line.last?.isNewline != true)
        return markup.paragraph(line, range: range, storage: storage, reveal: reveal,
                                caret: reveal ? active - range.location : nil, context: context)
    }

    private func isDownload(_ attachment: NSTextAttachment) -> Bool {
        guard let action = (attachment as? MediaAttachment)?.action, let source = media.wikiImages?.context.source else { return false }
        return AttachmentAction.target(action, from: source) != nil
    }

    /// Returns false for ordinary selection, modified clicks and non-rendered media.
    public func handleClick(at point: NSPoint, openLink: ((String) -> Void)? = nil, download: ((String) -> Void)? = nil) -> Bool {
        guard let view, view.isEditable, !view.hasMarkedText(), let text = view.textStorage?.mutableString else { return false }
        // A click in the right half of an attachment can resolve to a
        // following newline. Use the drawn fragment for cell hit testing.
        let position = NSPoint(x: point.x - view.textContainerOrigin.x, y: point.y - view.textContainerOrigin.y)
        if let content = view.textContentStorage, let fragment = view.textLayoutManager?.textLayoutFragment(for: position),
           let paragraph = fragment.textElement as? NSTextParagraph, paragraph.attributedString.length > 0,
           let attachment = paragraph.attributedString.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment,
           !(attachment is ModelLinkIcon),
           attachment is LivePreviewTableSection || openLink != nil || isDownload(attachment) {
            let start = fragment.rangeInElement.location
            let rect = fragment.frameForTextAttachment(at: start).offsetBy(dx: fragment.layoutFragmentFrame.minX, dy: fragment.layoutFragmentFrame.minY)
            guard rect.contains(position) else { return false }
            if let action = (attachment as? MediaAttachment)?.action, let activate = openLink ?? download {
                activate(action)
                return true
            }
            if let openLink, let link = (attachment as? MediaAttachment)?.wiki {
                openLink(link.href)
                return true
            }
            guard openLink == nil, let table = attachment as? LivePreviewTableSection else { return false }
            let offset = table.sourceOffset(at: CGPoint(x: position.x - rect.minX, y: position.y - rect.minY))
            let target = content.offset(from: content.documentRange.location, to: start) + offset
            guard target <= text.length else { return false }
            let anchor = point.y - view.visibleRect.minY
            view.window?.makeFirstResponder(view)
            view.setSelectedRange(NSRange(location: target, length: 0))
            selectionDidChange()
            restoreTableCaret(at: target, viewportY: anchor)
            return true
        }
        let offset = view.characterIndexForInsertion(at: point)
        guard offset <= text.length else { return false }
        let range = text.paragraphRange(for: NSRange(location: offset, length: 0))
        guard range.length > 0, range.length <= LivePreviewMarkup.maxLength else { return false }
        let line = text.substring(with: range)
        guard !media.isCode(at: range.location) else { return false }
        let context = listContext(at: range, in: text)
        guard !isIndentedCode(line, context: context) else { return false }
        let diagram = media.block(at: range.location)
        if let openLink {
            guard diagram == nil,
                  let href = markup.link(in: line, at: offset - range.location, context: context) ?? modelLink(at: point)?.href else { return false }
            openLink(href)
            return true
        }
        if let editing = tables.editing, NSLocationInRange(range.location, editing) { return false }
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
        guard let box = markup.task(in: line, context: context),
              !box.containsBracketOffset(active - range.location),
              let glyph = glyphRect(at: range.location + box.marker.location),
              glyph.insetBy(dx: -3, dy: -2).contains(point) else { return false }
        return toggle(box, in: range)
    }

    private func selectedTask() -> (LivePreviewMarkup.TaskBox, NSRange)? {
        guard let view, view.isEditable, !view.hasMarkedText(), let text = view.textStorage?.mutableString else { return nil }
        let caret = view.selectedRange().location
        guard caret <= text.length, !media.isCode(at: caret), media.block(at: caret) == nil else { return nil }
        let range = text.paragraphRange(for: NSRange(location: caret, length: 0))
        guard range.length > 0, range.length <= LivePreviewMarkup.maxLength,
              media.block(at: range.location) == nil, !media.isCode(at: range.location),
              let box = markup.task(in: text.substring(with: range), context: listContext(at: range, in: text)) else { return nil }
        return (box, range)
    }

    package func refreshAttachments() { media.refreshAttachments() }

    package var selectedAttachment: (href: String, imageDescription: String)? {
        guard let view, view.isEditable, !view.hasMarkedText(), let text = view.textStorage?.mutableString else { return nil }
        let selection = view.selectedRange()
        guard selection.length == 0, selection.location <= text.length else { return nil }
        let range = text.paragraphRange(for: selection)
        guard range.length <= LivePreviewMarkup.maxLength, !media.isCode(at: range.location),
              media.block(at: range.location) == nil else { return nil }
        let line = text.substring(with: range)
        guard let href = LivePreviewMedia.extractImageSource(from: line) else { return nil }
        if let link = WikiLink.decode(href) { return (link.href, link.imageDescription) }
        guard let source = media.wikiImages?.context.source, let path = MarkdownAttachment.path(href, from: source.relativePath, image: true) else { return nil }
        return (MarkdownAttachment.href(for: path), (path as NSString).lastPathComponent)
    }

    private func modelLinks(near offset: Int) -> [LivePreviewModelLink] {
        guard let view, view.isEditable, !view.hasMarkedText(), let text = view.textStorage?.mutableString, offset <= text.length else { return [] }
        let range = text.paragraphRange(for: NSRange(location: offset, length: 0))
        guard range.length > 0, range.length <= LivePreviewMarkup.maxLength,
              media.block(at: range.location) == nil, !media.isCode(at: range.location) else { return [] }
        let line = text.substring(with: range)
        let context = listContext(at: range, in: text)
        guard !isIndentedCode(line, context: context) else { return [] }
        return markup.modelLinks(in: line, at: offset - range.location, context: context).map { link in
            LivePreviewModelLink(href: link.href, name: link.name,
                                 range: NSRange(location: range.location + link.range.location, length: link.range.length))
        }
    }

    /// The model link holding the insertion point.
    package var selectedModel: LivePreviewModelLink? {
        guard let selection = view?.selectedRange(), selection.length == 0 else { return nil }
        return modelLinks(near: selection.location).first
    }

    /// The model link drawn under a point, including its cube.
    package func modelLink(at point: NSPoint) -> LivePreviewModelLink? {
        guard let view, let content = view.textContentStorage else { return nil }
        let links = modelLinks(near: view.characterIndexForInsertion(at: point))
        guard !links.isEmpty else { return nil }
        let position = NSPoint(x: point.x - view.textContainerOrigin.x, y: point.y - view.textContainerOrigin.y)
        // A rendered table is one picture. Its rows don't draw their own links.
        if let paragraph = view.textLayoutManager?.textLayoutFragment(for: position)?.textElement as? NSTextParagraph,
           paragraph.attributedString.length > 0,
           paragraph.attributedString.attribute(.attachment, at: 0, effectiveRange: nil) is LivePreviewTableSection { return nil }
        return links.first { link in
            // A text segment can leave out a cube at the start of its line.
            if glyphRect(at: link.range.location)?.contains(point) == true { return true }
            guard let start = content.location(content.documentRange.location, offsetBy: link.range.location),
                  let end = content.location(start, offsetBy: link.range.length),
                  let range = NSTextRange(location: start, end: end) else { return false }
            // The nearest character can belong to a link in a neighboring margin or line.
            var hit = false
            view.textLayoutManager?.enumerateTextSegments(in: range, type: .standard) { _, rect, _, _ in
                hit = rect.contains(position)
                return !hit
            }
            return hit
        }
    }

    public var canToggleTaskAtSelection: Bool { selectedTask() != nil }

    @discardableResult
    public func toggleTaskAtSelection() -> Bool {
        guard let (box, range) = selectedTask() else { return false }
        return toggle(box, in: range)
    }

    private func toggle(_ box: LivePreviewMarkup.TaskBox, in range: NSRange) -> Bool {
        guard let view, let text = view.textStorage?.mutableString else { return false }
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
              let end = storage.location(start, offsetBy: offset == storage.textStorage?.length ? 0 : 1),
              let range = NSTextRange(location: start, end: end) else { return nil }
        var frame: NSRect?
        view.textLayoutManager?.enumerateTextSegments(in: range, type: .standard) { _, rect, _, _ in
            frame = rect.offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
            return false
        }
        // Standard text segments can describe just the insertion edge of an attachment.
        if frame?.width == 0, let fragment = view.textLayoutManager?.textLayoutFragment(for: start) {
            let attachment = fragment.frameForTextAttachment(at: start)
            if !attachment.isEmpty {
                return attachment.offsetBy(dx: fragment.layoutFragmentFrame.minX + view.textContainerOrigin.x,
                                           dy: fragment.layoutFragmentFrame.minY + view.textContainerOrigin.y)
            }
        }
        return frame
    }
}
