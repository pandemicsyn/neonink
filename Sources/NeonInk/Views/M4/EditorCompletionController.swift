import AppKit
import NeonInkCore
import NeonInkRendering

@MainActor
final class EditorCompletionController: NSObject {
    private weak var view: MarkdownSourceTextView?
    private var source: EditorCompletionSource
    private let provider: EditorCompletionProvider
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
    private var selected = 0
    private(set) var panel: NSPanel?

    init(view: MarkdownSourceTextView, source: EditorCompletionSource, document: String, theme: ResolvedThemeSnapshot,
         visibleFrame: @escaping (NSScreen) -> NSRect = { $0.visibleFrame }) {
        self.visibleFrame = visibleFrame
        self.view = view
        self.source = source
        provider = EditorCompletionProvider(source)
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

    private var active: Bool {
        guard let view, let window = view.window, !window.isVisible || window.isKeyWindow else { return false }
        return view.isEditable && !view.hasMarkedText() && view.selectedRanges.count == 1 &&
            view.selectedRange().length == 0 && window.firstResponder === view
    }

    func changed(_ text: String) {
        close()
        guard !applying, active, let view, view.undoManager?.isUndoing != true, view.undoManager?.isRedoing != true,
              let storage = view.textStorage else { return }
        caret = view.selectedRange().location
        guard let next = MarkdownCompletion.token(in: storage.mutableString, caret: caret) else {
            dismissed = nil
            return
        }
        guard next.kind != dismissed?.kind || next.range.location != dismissed?.range.location else { return }
        dismissed = nil
        token = next
        if let window = view.window {
            for name in [NSWindow.didResignKeyNotification, NSWindow.didResizeNotification, NSWindow.didMoveNotification, NSWindow.willCloseNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(dismiss(_:)), name: name, object: window)
            }
        }
        snapshot = text
        lookup(next, text: text, refresh: false)
    }

    private func lookup(_ next: MarkdownCompletion, text: String, refresh: Bool) {
        request?.cancel()
        generation &+= 1
        refreshing = refresh
        let revision = generation
        request = Task { [weak self, provider, source] in
            if !refresh { try? await Task.sleep(for: .milliseconds(65)) }
            guard !Task.isCancelled else { return }
            let matches = await provider.results(next, text: text, snapshot: source)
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
            if allMatches != matches {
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
        view.applyUndoableEdit(.init(replacementRange: token.range, replacementText: replacement,
                                     resultingSelection: NSRange(location: end, length: 0), actionName: "Complete Markdown"))
    }

    private func show() {
        guard let view, let window = view.window, let screen = window.screen else { close(); return }
        let anchor = view.firstRect(forCharacterRange: view.selectedRange(), actualRange: nil)
        let visible = window.convertToScreen(view.convert(view.visibleRect, to: nil))
        guard visible.intersects(anchor.insetBy(dx: -1, dy: 0)) else { close(); return }
        let frame = visibleFrame(screen).insetBy(dx: 4, dy: 4)
        let column = frame.intersection(visible).insetBy(dx: 4, dy: 0)
        let width = min(360, floor(column.width))
        let below = anchor.minY - frame.minY
        let above = frame.maxY - anchor.maxY
        let count = min(allMatches.count, Int((max(above, below) - 10) / 26))
        guard count > 0, width > 40 else { close(); return }
        rows = Array(allMatches.prefix(count))
        selected = min(count - 1, selected)
        let height = CGFloat(count * 26 + 8)
        let x = floor(min(max(anchor.minX, column.minX), column.maxX - width))
        let y = below >= height + 2 ? anchor.minY - height - 2 : anchor.maxY + 2
        let popup = NSPanel(contentRect: NSRect(x: x, y: y, width: width, height: height),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        popup.backgroundColor = theme.colors.readerBackground.nsColor
        popup.hasShadow = true
        popup.becomesKeyOnlyIfNeeded = true
        popup.appearance = view.appearance
        guard let list = popup.contentView else { close(); return }
        list.setAccessibilityElement(true)
        list.setAccessibilityRole(.list)
        list.setAccessibilityLabel("Markdown suggestions")
        for (i, row) in rows.enumerated() {
            let button = NSButton(title: row.label, target: self, action: #selector(choose))
            button.tag = i
            button.isBordered = false
            button.refusesFirstResponder = true
            button.alignment = .left
            button.lineBreakMode = .byTruncatingMiddle
            button.contentTintColor = theme.colors.text.nsColor
            button.frame = NSRect(x: 6, y: height - CGFloat((i + 1) * 26) - 4, width: width - 12, height: 26)
            button.wantsLayer = true
            button.layer?.cornerRadius = 4
            button.setAccessibilityLabel(row.label)
            list.addSubview(button)
        }
        panel = popup
        if window.isVisible { window.addChildWindow(popup, ordered: .above) }
        let center = NotificationCenter.default
        if let clip = view.enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            center.addObserver(self, selector: #selector(dismiss(_:)), name: NSView.boundsDidChangeNotification, object: clip)
        }
        highlight()
    }

    private func highlight() {
        for button in panel?.contentView?.subviews.compactMap({ $0 as? NSButton }) ?? [] {
            let current = button.tag == selected
            button.layer?.backgroundColor = current ? theme.colors.selection.nsColor.cgColor : nil
            button.setAccessibilitySelected(current)
        }
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
            .announcement: "\(rows[selected].label), \(selected + 1) of \(rows.count)",
            .priority: NSAccessibilityPriorityLevel.medium.rawValue
        ])
    }
}
