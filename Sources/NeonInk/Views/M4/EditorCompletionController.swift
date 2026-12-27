import AppKit
import NeonInkCore
import NeonInkRendering

@MainActor
final class EditorCompletionController: NSObject {
    private weak var view: MarkdownSourceTextView?
    private let source: EditorCompletionSource
    private let provider: EditorCompletionProvider
    private let document: String
    private let theme: ResolvedThemeSnapshot
    private(set) var request: Task<Void, Never>?
    private var generation = 0
    private var token: MarkdownCompletion?
    private var caret = 0
    private var dismissed: MarkdownCompletion?
    private var applying = false
    private var rows: [CompletionRow] = []
    private var selected = 0
    private(set) var panel: NSPanel?

    init(view: MarkdownSourceTextView, source: EditorCompletionSource, document: String, theme: ResolvedThemeSnapshot) {
        self.view = view
        self.source = source
        provider = EditorCompletionProvider(source)
        self.document = document
        self.theme = theme
    }

    static func configure(_ view: MarkdownSourceTextView, source: EditorCompletionSource?, document: String, theme: ResolvedThemeSnapshot) {
        if let current = view.completion, current.document == document, current.source == source, current.theme == theme { return }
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
        guard next != dismissed else { return }
        dismissed = nil
        token = next
        if let window = view.window {
            NotificationCenter.default.addObserver(self, selector: #selector(dismiss(_:)), name: NSWindow.didResignKeyNotification, object: window)
        }
        let revision = generation
        request = Task { [weak self, provider] in
            try? await Task.sleep(for: .milliseconds(65))
            guard !Task.isCancelled else { return }
            let matches = await provider.results(next, text: text)
            guard let self, revision == generation, active, view.selectedRange().location == caret,
                  !matches.isEmpty else { return }
            rows = matches
            selected = 0
            show()
        }
    }

    func selectionChanged() {
        if !active || view?.selectedRange().location != caret { close() }
    }

    @objc private func dismiss(_ notification: Notification) { close() }

    func close() {
        generation &+= 1
        request?.cancel()
        request = nil
        token = nil
        rows = []
        NotificationCenter.default.removeObserver(self)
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
            accept(selected)
        default: return false
        }
        return true
    }

    @objc private func choose(_ sender: NSButton) { accept(sender.tag) }

    private func accept(_ index: Int) {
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
        let frame = screen.visibleFrame.insetBy(dx: 4, dy: 4)
        let column = frame.intersection(visible).insetBy(dx: 4, dy: 0)
        let width = min(360, floor(column.width))
        let below = anchor.minY - frame.minY
        let above = frame.maxY - anchor.maxY
        let count = min(rows.count, Int((max(above, below) - 10) / 26))
        guard count > 0, width > 40 else { close(); return }
        rows = Array(rows.prefix(count))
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
        center.addObserver(self, selector: #selector(dismiss(_:)), name: NSWindow.didResizeNotification, object: window)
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
