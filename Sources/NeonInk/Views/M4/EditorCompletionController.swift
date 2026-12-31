import AppKit
import NeonInkCore
import NeonInkRendering

@MainActor
final class EditorCompletionController: NSObject {
    private weak var view: MarkdownSourceTextView?
    private var source: EditorCompletionSource
    typealias Results = @Sendable (MarkdownCompletion, String, EditorCompletionSource) async -> [CompletionRow]
    private let results: Results
    private let document: String
    private let theme: ResolvedThemeSnapshot
    private(set) var request: Task<Void, Never>?
    private var generation = 0
    private var token: MarkdownCompletion?
    private var caret = 0
    private var dismissed: MarkdownCompletion?
    private var snapshot: String?
    private var refreshing = false
    private var pendingChoice: CompletionRow?
    private var applying = false
    private let visibleFrame: (NSScreen) -> NSRect
    private var allMatches: [CompletionRow] = []
    private var rows: [CompletionRow] = []
    private var shown: [CompletionRowButton.Content] = []
    private var selected = 0
    private(set) var panel: NSPanel?
    private var explainedKeys = false
    static let keyHelp = "Use the arrow keys to choose. Press Return or Tab to insert, or Escape to dismiss."

    init(view: MarkdownSourceTextView, source: EditorCompletionSource, document: String, theme: ResolvedThemeSnapshot,
         visibleFrame: @escaping (NSScreen) -> NSRect = { $0.visibleFrame }, results: Results? = nil) {
        self.visibleFrame = visibleFrame
        self.view = view
        self.source = source
        let provider = EditorCompletionProvider(source)
        self.results = results ?? { await provider.results($0, text: $1, snapshot: $2) }
        self.document = document
        self.theme = theme
    }

    static func configure(_ view: MarkdownSourceTextView, source: EditorCompletionSource?, document: String, theme: ResolvedThemeSnapshot) {
        if let current = view.completion, let source, current.document == document, current.theme == theme,
           current.source.library?.id == source.library?.id, current.source.path == source.path,
           current.source.library?.rootPath == source.library?.rootPath, current.source.library?.rootIdentity == source.library?.rootIdentity {
            if current.source != source {
                current.source = source
                if let token = current.token, let text = current.snapshot {
                    current.lookup(token, text: text, refresh: true)
                }
            }
            return
        }
        view.completion?.close()
        view.completion = source.map { EditorCompletionController(view: view, source: $0, document: document, theme: theme) }
    }

    var isCompleting: Bool { token != nil }

    private var active: Bool {
        guard let view, let window = view.window, !window.isVisible || window.isKeyWindow else { return false }
        return view.isEditable && !view.hasMarkedText() && view.selectedRanges.count == 1 &&
            view.selectedRange().length == 0 && window.firstResponder === view
    }

    /// Decide before lookup starts. Neither Escape nor an empty result should
    /// start a writing request for the same tag or link.
    @discardableResult
    func changed(_ text: String) -> Bool {
        close()
        guard !applying, active, let view, view.undoManager?.isUndoing != true, view.undoManager?.isRedoing != true,
              let storage = view.textStorage else { return applying }
        caret = view.selectedRange().location
        let input = MarkdownCompletion.input(in: storage.mutableString, caret: caret)
        guard case .candidate(let next) = input else {
            dismissed = nil
            if case .reserved = input { return true }
            return false
        }
        guard next.kind != dismissed?.kind || next.range.location != dismissed?.range.location else { return true }
        dismissed = nil
        token = next
        if let window = view.window {
            for name in [NSWindow.didResignKeyNotification, NSWindow.didResizeNotification, NSWindow.didMoveNotification, NSWindow.willCloseNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(dismiss(_:)), name: name, object: window)
            }
        }
        snapshot = text
        lookup(next, text: text, refresh: false)
        return true
    }

    private func lookup(_ next: MarkdownCompletion, text: String, refresh: Bool) {
        request?.cancel()
        generation &+= 1
        refreshing = refresh
        let revision = generation
        request = Task { [weak self, results, source] in
            if !refresh { try? await Task.sleep(for: .milliseconds(65)) }
            guard !Task.isCancelled else { return }
            let matches = await results(next, text, source)
            guard let self, revision == generation else { return }
            refreshing = false
            guard active, view?.selectedRange().location == caret, !matches.isEmpty else { close(); return }
            // A previously unique name or alias may now point at another note.
            if let previous = rows.first, previous.headingDocument != matches.first?.headingDocument {
                close()
                return
            }
            let choice = pendingChoice
            pendingChoice = nil
            // A new library name or another file with the same name can change
            // a row's location even when the suggestions stay the same.
            if allMatches != matches || rows.map(presentation(of:)) != shown {
                let label = rows.indices.contains(selected) ? rows[selected].label : nil
                allMatches = matches
                selected = matches.firstIndex { $0.label == label } ?? 0
                hidePanel()
                show()
            }
            if let choice, let index = rows.firstIndex(of: choice) { accept(index) }
        }
    }

    isolated deinit { close() }

    func selectionChanged() {
        if let dismissed, let view, let storage = view.textStorage {
            let current = MarkdownCompletion.token(in: storage.mutableString, caret: view.selectedRange().location)
            if !active || current?.kind != dismissed.kind || current?.range.location != dismissed.range.location { self.dismissed = nil }
        }
        if !active || view?.selectedRange().location != caret { close() }
    }

    @objc private func dismiss(_ notification: Notification) { close() }

    func reset() {
        dismissed = nil
        close()
    }

    func close() {
        generation &+= 1
        request?.cancel()
        request = nil
        token = nil
        allMatches = []
        rows = []
        shown = []
        refreshing = false
        pendingChoice = nil
        snapshot = nil
        NotificationCenter.default.removeObserver(self)
        hidePanel()
    }

    private func hidePanel() {
        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            self.panel = nil
        }
    }

    func handle(_ command: Selector) -> Bool {
        guard active else { close(); return false }
        guard let token, panel != nil, !rows.isEmpty else { return false }
        switch command {
        case #selector(NSResponder.cancelOperation(_:)):
            dismissed = token
            close()
        case #selector(NSResponder.moveDown(_:)):
            selected = (selected + 1) % rows.count
            highlight()
        case #selector(NSResponder.moveUp(_:)):
            selected = (selected + rows.count - 1) % rows.count
            highlight()
        case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertNewline(_:)):
            guard let storage = view?.textStorage, NSMaxRange(token.range) <= storage.length else { close(); return false }
            let existing = storage.mutableString.substring(with: token.range)
            if existing.utf8.elementsEqual(token.replacement(rows[selected].target).utf8) {
                close()
                return false
            }
            accept(selected)
        default: return false
        }
        return true
    }

    @objc private func choose(_ sender: NSButton) { accept(sender.tag) }

    private func accept(_ index: Int) {
        if refreshing, rows.indices.contains(index) { pendingChoice = rows[index]; return }
        defer { close() }
        guard active, let view, let token, rows.indices.contains(index), caret == view.selectedRange().location,
              let storage = view.textStorage, MarkdownCompletion.token(in: storage.mutableString, caret: caret) == token else { return }
        let replacement = token.replacement(rows[index].target)
        let end = token.range.location + replacement.utf16.count
        applying = true
        defer { applying = false }
        view.breakUndoCoalescing()
        let inserted = view.applyUndoableEdit(.init(replacementRange: token.range, replacementText: replacement,
                                                    resultingSelection: NSRange(location: end, length: 0), actionName: "Complete Markdown"))
        if inserted, token.kind == .tag, source.library?.isSample == false {
            UserDefaults.standard.set(true, forKey: NoteTagRequest.learnedKey)
        }
    }

    private func show() {
        guard let view, let window = view.window, let screen = window.screen else { close(); return }
        let anchor = view.firstRect(forCharacterRange: view.selectedRange(), actualRange: nil)
        let visible = window.convertToScreen(view.convert(view.visibleRect, to: nil))
        guard visible.intersects(anchor.insetBy(dx: -1, dy: 0)) else { close(); return }
        let frame = visibleFrame(screen).insetBy(dx: 4, dy: 4)
        let column = frame.intersection(visible).insetBy(dx: 12, dy: 0)
        let width = min(360, floor(column.width))
        guard width >= 80 else { close(); return }
        let below = anchor.minY - frame.minY
        let above = frame.maxY - anchor.maxY
        let rowHeight = CompletionRowButton.height(twoLines: token?.kind == .note)
        let room = max(above, below) - 10
        // A very short space goes to the suggestions first.
        let tagTitle = token?.kind == .tag ? (source.libraryLabel.isEmpty ? "Tags in this note" : "Tags in \(source.libraryLabel)") : nil
        let header: CGFloat = tagTitle != nil && room >= rowHeight + 24 && width >= 135 ? 24 : 0
        let hint = room >= rowHeight + header + Self.hintHeight ? keyHint(width: width - 28) : nil
        let footer = hint == nil ? 0 : Self.hintHeight
        let count = min(allMatches.count, Int((room - header - footer) / rowHeight))
        guard count > 0 else { close(); return }
        rows = Array(allMatches.prefix(count))
        shown = rows.map(presentation(of:))
        selected = min(count - 1, selected)
        let height = CGFloat(count) * rowHeight + 8 + footer + header
        let x = floor(min(max(anchor.minX, column.minX), column.maxX - width))
        let y = below >= height + 2 ? anchor.minY - height - 2 : anchor.maxY + 2
        let popup = NSPanel(contentRect: NSRect(x: x, y: y, width: width, height: height),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        popup.isOpaque = false
        popup.backgroundColor = .clear
        popup.hasShadow = true
        popup.becomesKeyOnlyIfNeeded = true
        popup.appearance = view.appearance
        guard let list = popup.contentView else { close(); return }
        list.wantsLayer = true
        list.layer?.backgroundColor = theme.colors.readerBackground.nsColor.cgColor
        list.layer?.borderColor = theme.colors.border.nsColor.cgColor
        list.layer?.borderWidth = 1
        list.layer?.cornerRadius = 10
        list.setAccessibilityElement(true)
        list.setAccessibilityRole(.list)
        list.setAccessibilityLabel(tagTitle ?? "Markdown suggestions")
        list.setAccessibilityHelp(Self.keyHelp)
        for (i, content) in shown.enumerated() {
            let frame = NSRect(x: 5, y: height - header - CGFloat(i + 1) * rowHeight - 4, width: width - 10, height: rowHeight)
            let button = CompletionRowButton(content, frame: frame)
            button.target = self
            button.action = #selector(choose)
            button.tag = i
            list.addSubview(button)
        }
        if let hint {
            let line = NSView(frame: NSRect(x: 1, y: footer, width: width - 2, height: 1))
            line.wantsLayer = true
            line.layer?.backgroundColor = theme.colors.border.nsColor.cgColor
            list.addSubview(line)
            hint.setFrameOrigin(NSPoint(x: 14, y: floor((footer - hint.frame.height) / 2)))
            list.addSubview(hint)
        }
        if let tagTitle, header > 0 {
            let title = NSTextField(labelWithString: tagTitle)
            title.font = .preferredFont(forTextStyle: .subheadline)
            title.textColor = theme.colors.mutedText.nsColor
            title.lineBreakMode = .byTruncatingTail
            title.setAccessibilityElement(false)
            title.frame = NSRect(x: 14, y: height - header, width: width - 28, height: header - 6)
            list.addSubview(title)
        }
        view.suggestion?.close()
        panel = popup
        if window.isVisible { window.addChildWindow(popup, ordered: .above) }
        let center = NotificationCenter.default
        if let clip = view.enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            center.addObserver(self, selector: #selector(dismiss(_:)), name: NSView.boundsDidChangeNotification, object: clip)
        }
        highlight()
    }

    private static let hintHeight: CGFloat = 28

    /// VoiceOver gets the full instructions from the list and the first announcement.
    private func keyHint(width: CGFloat) -> NSTextField? {
        for keys in ["↑↓ Choose     ↩ or ⇥ Insert     esc Dismiss", "↩ or ⇥ Insert     esc Dismiss"] {
            let label = NSTextField(labelWithString: keys)
            label.font = .preferredFont(forTextStyle: .subheadline)
            label.textColor = theme.colors.mutedText.nsColor
            label.setAccessibilityElement(false)
            label.sizeToFit()
            if label.frame.width <= width { return label }
        }
        return nil
    }

    private func presentation(of row: CompletionRow) -> CompletionRowButton.Content {
        switch token?.kind {
        case .note:
            guard let library = source.library else { break }
            let id = DocumentID(libraryID: library.id, relativePath: row.label)
            let paths = source.locations.breadcrumbs(id, library: source.libraryLabel.isEmpty ? library.displayName : source.libraryLabel)
            return .init(title: id.fileName, symbol: "doc.text", detail: .below(paths))
        case .tag:
            // Keep the spelling intact and explain only what the slash means.
            let parent = row.target.lastIndex(of: "/").map { row.target[..<$0] }
            return .init(title: row.label, symbol: "tag", detail: parent.map { .beside("Nested in #\($0)") })
        default: break
        }
        return .init(title: row.label, symbol: "text.alignleft", detail: nil)
    }

    private func highlight() {
        var name = ""
        for button in panel?.contentView?.subviews.compactMap({ $0 as? CompletionRowButton }) ?? [] {
            button.setSelected(button.tag == selected, colors: theme.colors)
            if button.tag == selected { name = button.accessibilityLabel() ?? "" }
        }
        let help = explainedKeys ? "" : ". " + Self.keyHelp
        explainedKeys = true
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
            .announcement: "\(name), \(selected + 1) of \(rows.count)\(help)",
            .priority: NSAccessibilityPriorityLevel.medium.rawValue
        ])
    }
}

/// One suggestion. Its labels are decorative so the button handles every click.
final class CompletionRowButton: NSButton {
    struct Content: Equatable {
        enum Detail: Equatable {
            /// The first path that fits, longest first.
            case below([String])
            /// A short note that gives way to the title.
            case beside(String)
        }

        let title: String
        let symbol: String
        let detail: Detail?
    }

    private static let titleFont = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .body).pointSize, weight: .medium)
    private static let detailFont = NSFont.preferredFont(forTextStyle: .callout)
    private static let textInset: CGFloat = 32

    private let titleLabel: NSTextField
    private var detailLabel: NSTextField?
    private let icon = NSImageView()

    static func height(twoLines: Bool) -> CGFloat {
        func line(_ font: NSFont) -> CGFloat { ceil(font.ascender - font.descender + font.leading) }
        return twoLines ? line(titleFont) + line(detailFont) + 11 : line(titleFont) + 11
    }

    /// The text as it appears, for checking what a narrow popup keeps.
    var visibleDetail: String? { detailLabel?.stringValue }

    init(_ content: Content, frame: NSRect) {
        titleLabel = Self.label(content.title, Self.titleFont)
        super.init(frame: frame)
        title = ""
        isBordered = false
        refusesFirstResponder = true
        wantsLayer = true
        layer?.cornerRadius = 6
        let width = frame.width - Self.textInset - 8
        let titleSize = titleLabel.frame.size
        titleLabel.frame = NSRect(x: Self.textInset, y: floor((frame.height - titleSize.height) / 2),
                                  width: min(width, titleSize.width), height: titleSize.height)
        switch content.detail {
        case .below(let paths):
            guard let full = paths.first else { break }
            let labels = paths.map { Self.label($0, Self.detailFont) }
            guard let label = labels.first(where: { $0.frame.width <= width }) ?? labels.last else { break }
            let gap = floor((frame.height - titleSize.height - label.frame.height) / 2)
            titleLabel.setFrameOrigin(NSPoint(x: Self.textInset, y: gap + label.frame.height))
            label.frame = NSRect(x: Self.textInset, y: gap, width: min(width, label.frame.width), height: label.frame.height)
            detailLabel = label
            toolTip = "\(full) › \(content.title)"
            setAccessibilityLabel("\(content.title), \(full)")
        case .beside(let note):
            let label = Self.label(note, Self.detailFont)
            if titleSize.width + 12 + label.frame.width <= width {
                label.setFrameOrigin(NSPoint(x: frame.width - 8 - label.frame.width, y: floor((frame.height - label.frame.height) / 2)))
                detailLabel = label
            }
            toolTip = content.title
            setAccessibilityLabel("\(content.title), \(note)")
        case nil:
            toolTip = content.title
            setAccessibilityLabel(content.title)
        }
        icon.image = NSImage(systemSymbolName: content.symbol, accessibilityDescription: nil)
        icon.frame = NSRect(x: 8, y: floor((frame.height - 16) / 2), width: 16, height: 16)
        icon.setAccessibilityElement(false)
        for view in [icon, titleLabel, detailLabel].compactMap(\.self) { addSubview(view) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func label(_ text: String, _ font: NSFont) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.lineBreakMode = .byTruncatingMiddle
        label.setAccessibilityElement(false)
        label.sizeToFit()
        return label
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    func setSelected(_ selected: Bool, colors: ThemePaletteColors) {
        layer?.backgroundColor = selected ? colors.selection.nsColor.cgColor : nil
        titleLabel.textColor = colors.text.nsColor
        detailLabel?.textColor = selected ? colors.text.nsColor : colors.mutedText.nsColor
        icon.contentTintColor = selected ? colors.accent.nsColor : colors.mutedText.nsColor
        setAccessibilitySelected(selected)
    }
}
